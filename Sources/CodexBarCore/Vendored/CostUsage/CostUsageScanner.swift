#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

// swiftlint:disable type_body_length file_length
enum CostUsageScanner {
    typealias CancellationCheck = () throws -> Void

    static let log = CodexBarLog.logger(LogCategories.tokenCost)
    static let codexActiveSessionLookbackDays = 30
    static let costScale = 1_000_000_000.0

    enum ClaudeLogProviderFilter: Equatable {
        case all
        case vertexAIOnly
        case excludeVertexAI
    }

    struct Options {
        var codexAdditionalSessionsRoots: [URL] = []
        var codexOverflowConfigURL: URL?
        var codexSessionsRoot: URL?
        var claudeProjectsRoots: [URL]?
        var cacheRoot: URL?
        var codexTraceDatabaseURL: URL?
        var refreshMinIntervalSeconds: TimeInterval = 60
        var claudeLogProviderFilter: ClaudeLogProviderFilter = .all
        /// Force a full rescan, ignoring per-file cache and incremental offsets.
        var forceRescan: Bool = false

        init(
            codexSessionsRoot: URL? = nil,
            claudeProjectsRoots: [URL]? = nil,
            cacheRoot: URL? = nil,
            codexTraceDatabaseURL: URL? = nil,
            claudeLogProviderFilter: ClaudeLogProviderFilter = .all,
            forceRescan: Bool = false)
        {
            self.codexSessionsRoot = codexSessionsRoot
            self.claudeProjectsRoots = claudeProjectsRoots
            self.cacheRoot = cacheRoot
            self.codexTraceDatabaseURL = codexTraceDatabaseURL
            self.claudeLogProviderFilter = claudeLogProviderFilter
            self.forceRescan = forceRescan
        }
    }

    struct CodexParseResult {
        let days: [String: [String: [Int]]]
        var parsedBytes: Int64
        let lastModel: String?
        let lastTotals: CostUsageCodexTotals?
        let lastCountedTotals: CostUsageCodexTotals?
        let lastRawTotalsBaseline: CostUsageCodexTotals?
        let hasDivergentTotals: Bool
        let lastCodexTurnID: String?
        let sessionId: String?
        let forkedFromId: String?
        let rows: [CodexUsageRow]
        var rolloutTimestamp: String? = nil
        var scanWindow: FileScanWindow? = nil
    }

    struct CodexUsageRow: Codable, Equatable {
        let day: String
        let model: String
        let turnID: String?
        let input: Int
        let cached: Int
        let output: Int
    }

    struct CodexRolloutIdentity: Hashable {
        let sessionId: String
        let timestamp: String?
    }

    struct CodexSessionIndexEntry: Codable {
        let size: Int64
        let mtimeUnixMs: Int64
        let fileIdentity: String
        let sessionId: String
        let rolloutTimestamp: String?

        func matches(_ metadata: CodexFileMetadata) -> Bool {
            self.size == metadata.size && self.mtimeUnixMs == metadata.mtimeUnixMs &&
                self.fileIdentity == metadata.fileId
        }
    }

    /// A missing bound means the complete log had no usage beyond that edge.
    struct FileScanWindow: Codable {
        let since: String?
        let until: String?

        func appending(_ delta: Self) -> Self {
            Self(
                since: [self.since, delta.since].compactMap(\.self).max(),
                until: [self.until, delta.until].compactMap(\.self).min())
        }

        func covers(_ range: CostUsageDayRange) -> Bool {
            (self.since.map { $0 <= range.scanSinceKey } ?? true) &&
                (self.until.map { $0 >= range.scanUntilKey } ?? true)
        }
    }

    struct CodexCheckpoint: Codable {
        let since: String
        let until: String
        let prioritySource: String
        let priorityTurns: [String: String]
        var visited: Set<String>
        var lostDaysOutsideScanWindow: Bool
    }

    struct CodexScanState {
        var seenSessionIds: Set<CodexRolloutIdentity> = []
        var seenFileIds: Set<String> = []
        var changedPaths: Set<String> = []
        var lostDaysOutsideScanWindow = false
    }

    private struct CodexTimestampedTotals {
        let timestamp: String
        let date: Date?
        let totals: CostUsageCodexTotals
    }

    enum CodexForkBaseline {
        case resolved(CostUsageCodexTotals?)
        case unresolved
    }

    private static func codexTotalsEqual(_ lhs: CostUsageCodexTotals?, _ rhs: CostUsageCodexTotals?) -> Bool {
        lhs?.input == rhs?.input && lhs?.cached == rhs?.cached && lhs?.output == rhs?.output
    }

    private static func codexTotalsAtLeast(_ lhs: CostUsageCodexTotals, _ rhs: CostUsageCodexTotals) -> Bool {
        lhs.input >= rhs.input && lhs.cached >= rhs.cached && lhs.output >= rhs.output
    }

    private static func codexTotalsAtMost(_ lhs: CostUsageCodexTotals, _ rhs: CostUsageCodexTotals) -> Bool {
        lhs.input <= rhs.input && lhs.cached <= rhs.cached && lhs.output <= rhs.output
    }

    private static func codexShouldPreferTotalDelta(
        rawBaseline: CostUsageCodexTotals?,
        currentTotal: CostUsageCodexTotals,
        totalDelta: CostUsageCodexTotals,
        lastDelta: CostUsageCodexTotals,
        sawDivergentTotals: Bool) -> Bool
    {
        guard !sawDivergentTotals, let rawBaseline else { return false }
        return Self.codexTotalsAtLeast(currentTotal, rawBaseline)
            && Self.codexTotalsAtMost(totalDelta, lastDelta)
    }

    private static func codexAddTotals(
        _ lhs: CostUsageCodexTotals,
        _ rhs: CostUsageCodexTotals) -> CostUsageCodexTotals
    {
        CostUsageCodexTotals(
            input: lhs.input + rhs.input,
            cached: lhs.cached + rhs.cached,
            output: lhs.output + rhs.output)
    }

    private static func codexMinTotals(
        _ lhs: CostUsageCodexTotals,
        _ rhs: CostUsageCodexTotals) -> CostUsageCodexTotals
    {
        CostUsageCodexTotals(
            input: min(lhs.input, rhs.input),
            cached: min(lhs.cached, rhs.cached),
            output: min(lhs.output, rhs.output))
    }

    private static func codexTotalDelta(
        from baseline: CostUsageCodexTotals?,
        to current: CostUsageCodexTotals) -> CostUsageCodexTotals
    {
        let baseline = baseline ?? .init(input: 0, cached: 0, output: 0)
        return CostUsageCodexTotals(
            input: max(0, current.input - baseline.input),
            cached: max(0, current.cached - baseline.cached),
            output: max(0, current.output - baseline.output))
    }

    private static func codexDivergentTotalDelta(
        rawBaseline: CostUsageCodexTotals?,
        countedBaseline: CostUsageCodexTotals?,
        current: CostUsageCodexTotals) -> CostUsageCodexTotals
    {
        let rawBaseline = rawBaseline ?? .init(input: 0, cached: 0, output: 0)
        let countedBaseline = countedBaseline ?? .init(input: 0, cached: 0, output: 0)

        func delta(raw: Int, counted: Int, current: Int) -> Int {
            if current >= raw {
                return max(0, current - raw)
            }
            return max(0, current - counted)
        }

        return CostUsageCodexTotals(
            input: delta(raw: rawBaseline.input, counted: countedBaseline.input, current: current.input),
            cached: delta(raw: rawBaseline.cached, counted: countedBaseline.cached, current: current.cached),
            output: delta(raw: rawBaseline.output, counted: countedBaseline.output, current: current.output))
    }

    struct CodexScanResources {
        let fileIndex: CodexSessionFileIndex
        let inheritedResolver: CodexInheritedTotalsResolver
        let modelsDevCatalog: ModelsDevCatalog?
        let modelsDevCacheRoot: URL?
        let priorityTurns: [String: CodexPriorityTurnMetadata]
    }

    struct CodexFileScanContext {
        let range: CostUsageDayRange
        let forceFullScan: Bool
        let dropDeferredCodexRows: Bool
        let requiresTurnIDCache: Bool
        let changedPriorityTurnIDs: Set<String>
        let resources: CodexScanResources
        let checkCancellation: CancellationCheck?
    }

    struct CodexRefreshPlan {
        let refreshMs: Int64
        let roots: [URL]
        let rootsFingerprint: [String: Int64]
        let rootsChanged: Bool
        let windowExpanded: Bool
        let needsCostCacheMigration: Bool
        let modelsDevCatalog: ModelsDevCatalog
        let codexPriorityMetadataKey: String
        let hasPriorityMetadata: Bool
        let priorityTurns: [String: CodexPriorityTurnMetadata]
        let priorityTurnKeys: [String: String]
        let priorityTurnIDsByDay: [String: [String]]
        let changedPriceModels: Set<String>
        let priorityMetadataChanged: Bool
        let priorityTurnsChanged: Bool
        let needsTurnIDCacheMigration: Bool
        let changedPriorityTurnIDs: Set<String>
        let shouldRefresh: Bool
    }

    final class CodexSessionFileIndex {
        private let files: [URL]
        private let filePaths: Set<String>
        private let roots: [URL]
        private let cachedFiles: [String: CostUsageFileUsage]
        private let checkCancellation: CancellationCheck?
        private var nextUnindexedFile = 0
        private var didIndexRoots = false
        private var fileURLBySessionId: [String: URL] = [:]
        private var missingSessionIds: Set<String> = []
        private(set) var savedMetadata: [String: CodexSessionIndexEntry]

        init(
            files: [URL],
            roots: [URL],
            cachedFiles: [String: CostUsageFileUsage],
            cachedSessionFiles: [String: URL] = [:],
            savedMetadata: [String: CodexSessionIndexEntry] = [:],
            checkCancellation: CancellationCheck? = nil)
        {
            self.files = files
            self.filePaths = Set(files.map(\.path))
            self.roots = roots
            self.cachedFiles = cachedFiles
            self.fileURLBySessionId = cachedSessionFiles
            self.savedMetadata = savedMetadata
            self.checkCancellation = checkCancellation
        }

        func remember(fileURL: URL, sessionId: String?) {
            self.savedMetadata.removeValue(forKey: fileURL.path)
            guard let sessionId, !sessionId.isEmpty else { return }
            self.fileURLBySessionId[sessionId] = fileURL
        }

        func rememberMetadata(_ metadata: CodexFileMetadata, sessionId: String, timestamp: String?) {
            guard let identity = metadata.fileId else { return }
            self.savedMetadata[metadata.path] = CodexSessionIndexEntry(
                size: metadata.size, mtimeUnixMs: metadata.mtimeUnixMs, fileIdentity: identity,
                sessionId: sessionId, rolloutTimestamp: timestamp)
        }

        func cachedRolloutIdentity(for metadata: CodexFileMetadata) -> CodexRolloutIdentity? {
            guard let entry = self.savedMetadata[metadata.path], entry.matches(metadata) else { return nil }
            return CodexRolloutIdentity(sessionId: entry.sessionId, timestamp: entry.rolloutTimestamp)
        }

        func fileURL(for sessionId: String) throws -> URL? {
            if let cached = self.fileURLBySessionId[sessionId] {
                return cached
            }
            if self.missingSessionIds.contains(sessionId) {
                return nil
            }

            while self.nextUnindexedFile < self.files.count {
                try self.checkCancellation?()
                let fileURL = self.files[self.nextUnindexedFile]
                self.nextUnindexedFile += 1
                guard let indexedSessionId = try self.sessionID(in: fileURL) else {
                    continue
                }
                self.fileURLBySessionId[indexedSessionId] = fileURL
                if indexedSessionId == sessionId {
                    return fileURL
                }
            }

            if !self.didIndexRoots {
                try self.indexRoots()
                if let indexed = self.fileURLBySessionId[sessionId] {
                    return indexed
                }
            }

            self.missingSessionIds.insert(sessionId)
            return nil
        }

        private func indexRoots() throws {
            self.didIndexRoots = true
            guard !self.roots.isEmpty else { return }
            for root in self.roots {
                try self.checkCancellation?()
                guard let enumerator = FileManager.default.enumerator(
                    at: root,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants])
                else { continue }

                while let fileURL = enumerator.nextObject() as? URL {
                    try self.checkCancellation?()
                    guard CostUsageLogFile.isCodexSessionLog(fileURL) else { continue }
                    guard !self.filePaths.contains(fileURL.path) else { continue }
                    guard let indexedSessionId = try self.sessionID(in: fileURL) else {
                        continue
                    }
                    self.fileURLBySessionId[indexedSessionId] = fileURL
                }
            }
        }

        private func sessionID(in fileURL: URL) throws -> String? {
            let metadata = CostUsageScanner.codexFileMetadata(fileURL: fileURL)
            if let cached = self.cachedFiles[metadata.path],
               cached.sessionId != nil || cached.codexScanWindow != nil || CostUsageLogFile.isCompressed(fileURL),
               cached.size == metadata.size, cached.mtimeUnixMs == metadata.mtimeUnixMs,
               let fileID = metadata.fileId, cached.fileIdentity == fileID
            {
                return cached.sessionId
            }
            if let cached = self.cachedRolloutIdentity(for: metadata) {
                return cached.sessionId
            }
            guard let parsed = try CostUsageScanner.parseCodexSessionMetadata(
                fileURL: fileURL, checkCancellation: self.checkCancellation), let sessionId = parsed.sessionId
            else { return nil }
            self.rememberMetadata(metadata, sessionId: sessionId, timestamp: parsed.forkTimestamp)
            return sessionId
        }
    }

    final class CodexInheritedTotalsResolver {
        private let fileIndex: CodexSessionFileIndex
        private let checkCancellation: CancellationCheck?
        private var snapshotsBySessionId: [String: [CodexTimestampedTotals]] = [:]

        init(fileIndex: CodexSessionFileIndex, checkCancellation: CancellationCheck?) {
            self.fileIndex = fileIndex
            self.checkCancellation = checkCancellation
        }

        func inheritedTotals(for sessionId: String, atOrBefore cutoffTimestamp: String) throws -> CodexForkBaseline {
            guard !cutoffTimestamp.isEmpty else {
                CostUsageScanner.log.warning(
                    "Codex cost usage fork timestamp missing; treating parent baseline as unresolved",
                    metadata: ["sessionId": sessionId])
                return .unresolved
            }
            let cutoffDate = CostUsageScanner.dateFromTimestamp(cutoffTimestamp)
            if cutoffDate == nil {
                CostUsageScanner.log.warning(
                    "Codex cost usage could not parse fork timestamp; falling back to lexical comparison",
                    metadata: ["sessionId": sessionId, "timestamp": cutoffTimestamp])
            }
            guard let snapshots = try self.snapshots(for: sessionId) else { return .unresolved }
            var inherited: CostUsageCodexTotals?
            for snapshot in snapshots {
                let isAtOrBefore: Bool = if let snapshotDate = snapshot.date, let cutoffDate {
                    snapshotDate <= cutoffDate
                } else {
                    snapshot.timestamp <= cutoffTimestamp
                }
                if isAtOrBefore {
                    inherited = snapshot.totals
                }
            }
            return .resolved(inherited)
        }

        private func snapshots(for sessionId: String) throws -> [CodexTimestampedTotals]? {
            if let cached = self.snapshotsBySessionId[sessionId] {
                return cached
            }
            try self.checkCancellation?()
            guard let fileURL = try self.fileIndex.fileURL(for: sessionId) else {
                CostUsageScanner.log.warning(
                    "Codex cost usage parent session file not found",
                    metadata: ["sessionId": sessionId])
                return nil
            }
            let parsed = try CostUsageScanner.parseCodexTokenSnapshots(
                fileURL: fileURL,
                checkCancellation: self.checkCancellation)
            guard let parsedSessionId = parsed.sessionId else {
                CostUsageScanner.log.warning(
                    "Codex cost usage parent session missing session metadata",
                    metadata: ["sessionId": sessionId, "path": fileURL.path])
                return nil
            }
            if parsedSessionId != sessionId {
                CostUsageScanner.log.warning(
                    "Codex cost usage parent session resolved to mismatched session id",
                    metadata: [
                        "requestedSessionId": sessionId,
                        "resolvedSessionId": parsedSessionId,
                        "path": fileURL.path,
                    ])
                return nil
            }
            self.snapshotsBySessionId[sessionId] = parsed.snapshots
            return parsed.snapshots
        }
    }

    struct ClaudeParseResult {
        let days: [String: [String: [Int]]]
        let rows: ClaudeStoredRows
        let parsedBytes: Int64
        let endOffset: Int64?
        let finalAccount: String?
        var scanWindow: FileScanWindow? = nil
    }

    enum ClaudePathRole: String, Codable {
        case parent
        case subagent
    }

    struct ClaudeUsageRow: Codable, Equatable {
        let dayKey: String
        var model: String
        var sessionId: String?
        let messageId: String?
        let requestId: String?
        let timestampUnixMs: Int64?
        let isSidechain: Bool
        let pathRole: ClaudePathRole
        let input: Int
        let cacheRead: Int
        let cacheCreate: Int
        let cacheCreate1h: Int?
        let output: Int
        let costNanos: Int
        let costPriced: Bool?
        /// "uuid:<accountUuid>" from the transcript's own account marker, or "slot:<n>" for a
        /// claude-swap per-account home. Nil when the log names no account.
        var account: String? = nil
    }

    static func loadDailyReport(
        provider: UsageProvider,
        since: Date,
        until: Date,
        now: Date = Date(),
        options: Options = Options()) -> CostUsageDailyReport
    {
        (
            try? self.loadDailyReportCancellable(
                provider: provider,
                since: since,
                until: until,
                now: now,
                options: options,
                checkCancellation: nil)) ?? CostUsageDailyReport(data: [], summary: nil)
    }

    static func loadDailyReportCancellable(
        provider: UsageProvider,
        since: Date,
        until: Date,
        now: Date = Date(),
        options: Options = Options(),
        checkCancellation: CancellationCheck?) throws -> CostUsageDailyReport
    {
        let range = CostUsageDayRange(since: since, until: until)
        let emptyReport = CostUsageDailyReport(data: [], summary: nil)
        try checkCancellation?()

        switch provider {
        case .codex, .claude:
            return try self.loadLocalDaily(
                provider: provider, range: range, now: now, options: options, checkCancellation: checkCancellation)
        case .vertexai:
            var filtered = options
            if filtered.claudeLogProviderFilter == .all {
                filtered.claudeLogProviderFilter = .vertexAIOnly
            }
            return try self.loadClaudeDaily(
                provider: .vertexai,
                range: range,
                now: now,
                options: filtered,
                checkCancellation: checkCancellation)
        case .openai, .azureopenai, .zai, .gemini, .antigravity, .cursor, .opencode, .opencodego, .alibaba,
             .alibabatokenplan, .factory,
             .copilot, .devin, .minimax, .manus, .kilo, .kiro, .kimi, .kimik2, .moonshot, .augment, .jetbrains, .amp,
             .ollama, .t3chat, .synthetic, .openrouter, .elevenlabs, .warp, .perplexity, .mimo, .doubao, .abacus,
             .mistral, .deepseek, .codebuff, .crof, .windsurf, .venice, .commandcode, .stepfun, .bedrock, .grok,
             .groq, .llmproxy, .deepgram, .gx:
            return emptyReport
        }
    }

    private static func loadLocalDaily(
        provider: UsageProvider,
        range: CostUsageDayRange,
        now: Date,
        options: Options,
        checkCancellation: CancellationCheck?) throws -> CostUsageDailyReport
    {
        func scan() throws -> CostUsageDailyReport {
            if provider == .codex {
                return try self.loadCodexDaily(
                    range: range, now: now, options: options, checkCancellation: checkCancellation)
            }
            return try self.loadClaudeDaily(
                provider: provider, range: range, now: now, options: options, checkCancellation: checkCancellation)
        }

        // Claude checks its cached file metadata during the scan itself.
        guard provider == .codex, !options.forceRescan, options.refreshMinIntervalSeconds > 0 else {
            return try scan()
        }
        let roots = self.codexSessionsRoots(options: options)
        let supportingFiles = self.codexPriorityDatabases(options: options)
            .flatMap { [$0, URL(fileURLWithPath: $0.path + "-wal")] }
        let sideFiles = supportingFiles + [ModelsDevCache.cacheFileURL(cacheRoot: options.cacheRoot)]
        return try self.scanOrReuseReport(provider: provider, inputs: {
            try self.idleScanInputs(
                provider: provider, roots: roots, sideFiles: sideFiles, range: range,
                options: options, checkCancellation: checkCancellation)
        }, scan: scan)
    }

    // MARK: - Day keys

    struct CostUsageDayRange: Equatable {
        let sinceKey: String
        let untilKey: String
        let scanSinceKey: String
        let scanUntilKey: String

        init(since: Date, until: Date) {
            self.sinceKey = Self.dayKey(from: since)
            self.untilKey = Self.dayKey(from: until)
            self.scanSinceKey = Self.dayKey(from: Calendar.current.date(byAdding: .day, value: -1, to: since) ?? since)
            self.scanUntilKey = Self.dayKey(from: Calendar.current.date(byAdding: .day, value: 1, to: until) ?? until)
        }

        init(sinceKey: String, untilKey: String) {
            self.sinceKey = sinceKey
            self.untilKey = untilKey
            self.scanSinceKey = sinceKey
            self.scanUntilKey = untilKey
        }

        static func dayKey(from date: Date) -> String {
            let cal = Calendar.current
            let comps = cal.dateComponents([.year, .month, .day], from: date)
            return FastISO8601Timestamp.formatDayKey(
                year: comps.year ?? 1970,
                month: comps.month ?? 1,
                day: comps.day ?? 1)
        }

        static func isInRange(dayKey: String, since: String, until: String) -> Bool {
            if dayKey < since { return false }
            if dayKey > until { return false }
            return true
        }
    }

    // MARK: - Codex

    private static func defaultCodexSessionsRoot(options: Options) -> URL {
        if let override = options.codexSessionsRoot { return override }
        let env = ProcessInfo.processInfo.environment["CODEX_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let env, !env.isEmpty {
            return URL(fileURLWithPath: env).appendingPathComponent("sessions", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex", isDirectory: true)
            .appendingPathComponent("sessions", isDirectory: true)
    }

    private static func codexOverflowConfiguration(options: Options) -> CodexOverflowConfiguration? {
        let configURL = options.codexOverflowConfigURL
            ?? (options.codexSessionsRoot == nil ? CodexOverflowConfiguration.configurationURL() : nil)
        return configURL.flatMap { CodexOverflowConfiguration.load(from: $0) }
    }

    private static func codexSessionsRoots(options: Options) -> [URL] {
        var seen: Set<String> = []
        let overflow = self.codexOverflowConfiguration(options: options)
        let overflowRoots = overflow.map { [$0.homeURL.appendingPathComponent("sessions", isDirectory: true)] } ?? []
        return ([self.defaultCodexSessionsRoot(options: options)] + options.codexAdditionalSessionsRoots + overflowRoots)
            .flatMap { root in
                [root] + (self.codexArchivedSessionsRoot(sessionsRoot: root).map { [$0] } ?? [])
            }.filter { seen.insert($0.resolvingSymlinksInPath().path).inserted }
    }

    private static func codexArchivedSessionsRoot(sessionsRoot: URL) -> URL? {
        guard sessionsRoot.lastPathComponent == "sessions" else { return nil }
        return sessionsRoot
            .deletingLastPathComponent()
            .appendingPathComponent("archived_sessions", isDirectory: true)
    }

    private static func listCodexSessionFiles(
        root: URL,
        scanSinceKey: String,
        scanUntilKey: String,
        includeRecursive: Bool,
        checkCancellation: CancellationCheck?) throws -> [URL]
    {
        try checkCancellation?()
        let partitioned = try self.listCodexSessionFilesByDatePartition(
            root: root,
            scanSinceKey: scanSinceKey,
            scanUntilKey: scanUntilKey,
            checkCancellation: checkCancellation)
        let flat = try self.listCodexSessionFilesFlat(
            root: root,
            scanSinceKey: scanSinceKey,
            scanUntilKey: scanUntilKey,
            checkCancellation: checkCancellation)
        let recursive = includeRecursive
            ? try self.listCodexLegacySessionFilesRecursive(root: root, checkCancellation: checkCancellation)
            : []
        var seen: Set<String> = []
        var out: [URL] = []
        for item in partitioned + flat + recursive where !seen.contains(item.path) {
            try checkCancellation?()
            seen.insert(item.path)
            out.append(item)
        }
        return out
    }

    private static func cachedCodexSessionFiles(
        cache: CostUsageCache,
        range: CostUsageDayRange,
        roots: [URL],
        excludingPaths: Set<String>) -> [URL]
    {
        cache.files.compactMap { path, usage in
            guard !excludingPaths.contains(path) else { return nil }
            let hasRelevantDay = usage.days.keys.contains {
                CostUsageDayRange.isInRange(dayKey: $0, since: range.scanSinceKey, until: range.scanUntilKey)
            }
            guard hasRelevantDay else { return nil }
            guard FileManager.default.fileExists(atPath: path) else { return nil }
            let fileURL = URL(fileURLWithPath: path)
            guard Self.isWithinCodexRoots(fileURL: fileURL, roots: roots) else { return nil }
            return fileURL
        }
    }

    private static func cachedCodexSessionIndex(
        cache: CostUsageCache,
        roots: [URL],
        knownExistingPaths: Set<String>) -> [String: URL]
    {
        var out: [String: URL] = [:]
        for (path, usage) in cache.files {
            guard let sessionId = usage.sessionId, !sessionId.isEmpty else { continue }
            if knownExistingPaths.contains(path) {
                out[sessionId] = URL(fileURLWithPath: path)
                continue
            }
            guard FileManager.default.fileExists(atPath: path) else { continue }
            let fileURL = URL(fileURLWithPath: path)
            guard Self.isWithinCodexRoots(fileURL: fileURL, roots: roots) else { continue }
            out[sessionId] = fileURL
        }
        return out
    }

    private static func codexRootsFingerprint(_ roots: [URL]) -> [String: Int64] {
        var out: [String: Int64] = [:]
        for root in roots {
            out[root.standardizedFileURL.path] = 0
        }
        return out
    }

    static func codexRootsFingerprint(options: Options) -> [String: Int64] {
        self.codexRootsFingerprint(self.codexSessionsRoots(options: options))
    }

    private static func codexPriorityDatabases(options: Options) -> [URL] {
        let overflowDatabase = Self.codexOverflowConfiguration(options: options)?.homeURL
            .appendingPathComponent("logs_2.sqlite")
        return [options.codexTraceDatabaseURL ?? Self.defaultCodexPriorityDatabaseURL()]
            + (overflowDatabase.map { [$0] } ?? [])
    }

    private static func codexPriorityMetadataKey(databaseURL: URL?) -> String {
        let url = databaseURL ?? self.defaultCodexPriorityDatabaseURL()
        let path = url.standardizedFileURL.path
        return FileManager.default.fileExists(atPath: path) ? "sqlite:\(path)" : "missing:\(path)"
    }

    private static func codexPriorityMetadataChanged(old: String?, new: String) -> Bool {
        guard let old, old != new else { return false }
        return new.hasPrefix("sqlite:")
    }

    private static func codexPriorityTurnKeys(
        _ priorityTurns: [String: CodexPriorityTurnMetadata]) -> [String: String]
    {
        var partsByDay: [String: [String]] = [:]
        for (turnID, turn) in priorityTurns {
            guard let dayKey = self.codexPriorityDayKey(turn) else { continue }
            partsByDay[dayKey, default: []].append([
                turnID,
                turn.model ?? "",
                turn.timestamp ?? "",
                turn.threadID ?? "",
            ].joined(separator: "|"))
        }
        var out: [String: String] = [:]
        for (dayKey, parts) in partsByDay {
            out[dayKey] = self.sha256Hex(Data(parts.sorted().joined(separator: "\n").utf8))
        }
        return out
    }

    private static func codexPriorityTurnIDsByDay(
        _ priorityTurns: [String: CodexPriorityTurnMetadata]) -> [String: [String]]
    {
        var out: [String: Set<String>] = [:]
        for (turnID, turn) in priorityTurns {
            guard let dayKey = self.codexPriorityDayKey(turn) else { continue }
            out[dayKey, default: []].insert(turnID)
        }
        return out.mapValues { $0.sorted() }
    }

    private static func codexPriorityDayKey(_ turn: CodexPriorityTurnMetadata) -> String? {
        guard let timestamp = turn.timestamp else { return nil }
        let dayKeyFromEpoch = Int64(timestamp).map {
            CostUsageDayRange.dayKey(from: Date(timeIntervalSince1970: TimeInterval($0)))
        }
        return dayKeyFromEpoch ?? self.dayKeyFromTimestamp(timestamp) ?? self.dayKeyFromParsedISO(timestamp)
    }

    private static func codexPriorityTurnKeysChanged(
        old: [String: String]?,
        new: [String: String],
        range: CostUsageDayRange) -> Bool
    {
        for dayKey in self.dayKeys(sinceKey: range.scanSinceKey, untilKey: range.scanUntilKey)
            where old?[dayKey] != new[dayKey]
        {
            return true
        }
        return false
    }

    private static func changedPriorityTurnIDs(
        old: [String: [String]]?,
        new: [String: [String]],
        oldKeys: [String: String]?,
        newKeys: [String: String],
        range: CostUsageDayRange) -> Set<String>
    {
        var out = Set<String>()
        for dayKey in self.dayKeys(sinceKey: range.scanSinceKey, untilKey: range.scanUntilKey) {
            let oldIDs = Set(old?[dayKey] ?? [])
            let newIDs = Set(new[dayKey] ?? [])
            if oldIDs != newIDs || oldKeys?[dayKey] != newKeys[dayKey] {
                out.formUnion(oldIDs)
                out.formUnion(newIDs)
            }
        }
        return out
    }

    private static func mergePriorityTurnKeys(
        existing: [String: String]?,
        new: [String: String],
        range: CostUsageDayRange,
        retainedSinceKey: String,
        retainedUntilKey: String) -> [String: String]?
    {
        var out = existing ?? [:]
        for dayKey in self.dayKeys(sinceKey: range.scanSinceKey, untilKey: range.scanUntilKey) {
            out[dayKey] = new[dayKey]
        }
        out = out.filter { key, _ in
            CostUsageDayRange.isInRange(dayKey: key, since: retainedSinceKey, until: retainedUntilKey)
        }
        return out.isEmpty ? nil : out
    }

    private static func mergePriorityTurnIDsByDay(
        existing: [String: [String]]?,
        new: [String: [String]],
        range: CostUsageDayRange,
        retainedSinceKey: String,
        retainedUntilKey: String) -> [String: [String]]?
    {
        var out = existing ?? [:]
        for dayKey in self.dayKeys(sinceKey: range.scanSinceKey, untilKey: range.scanUntilKey) {
            out[dayKey] = new[dayKey] ?? []
        }
        out = out.filter { key, _ in
            CostUsageDayRange.isInRange(dayKey: key, since: retainedSinceKey, until: retainedUntilKey)
        }
        return out.isEmpty ? nil : out
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func listCodexRecentlyModifiedFiles(
        root: URL,
        scanSinceKey: String,
        scanUntilKey: String,
        modifiedSince: Date,
        checkCancellation: CancellationCheck?) throws -> [URL]
    {
        let lookbackSinceKey = self.dayKey(scanSinceKey, addingDays: -self.codexActiveSessionLookbackDays)
            ?? scanSinceKey
        let partitioned = try self.listCodexSessionFilesByDatePartition(
            root: root,
            scanSinceKey: lookbackSinceKey,
            scanUntilKey: scanUntilKey,
            checkCancellation: checkCancellation)
        let partitionedModified = try self.filterRecentlyModified(
            files: partitioned,
            modifiedSince: modifiedSince,
            checkCancellation: checkCancellation)

        let legacyRecursive = try self.listCodexRecentlyModifiedFilesRecursive(
            root: root,
            modifiedSince: modifiedSince,
            checkCancellation: checkCancellation)
        var seen = Set(partitionedModified.map(\.path))
        var out = partitionedModified
        for fileURL in legacyRecursive where !seen.contains(fileURL.path) {
            try checkCancellation?()
            seen.insert(fileURL.path)
            out.append(fileURL)
        }
        return out
    }

    private static func filterRecentlyModified(
        files: [URL],
        modifiedSince: Date,
        checkCancellation: CancellationCheck?) throws -> [URL]
    {
        var out: [URL] = []
        for fileURL in files {
            try checkCancellation?()
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
            guard values?.isRegularFile == true else { continue }
            guard let modifiedAt = values?.contentModificationDate else { continue }
            if modifiedAt >= modifiedSince {
                out.append(fileURL)
            }
        }
        return out
    }

    private static func isDatePartitionComponent(_ value: String, length: Int) -> Bool {
        value.count == length && value.allSatisfy(\.isNumber)
    }

    private static func dayKey(_ dayKey: String, addingDays days: Int) -> String? {
        guard let date = self.parseDayKey(dayKey) else { return nil }
        guard let shifted = Calendar.current.date(byAdding: .day, value: days, to: date) else { return nil }
        return CostUsageDayRange.dayKey(from: shifted)
    }

    private static func dayKeys(sinceKey: String, untilKey: String) -> [String] {
        guard let since = self.parseDayKey(sinceKey),
              self.parseDayKey(untilKey) != nil
        else { return sinceKey <= untilKey ? [sinceKey] : [] }

        var out: [String] = []
        var cursor = since
        let calendar = Calendar.current
        while CostUsageDayRange.dayKey(from: cursor) <= untilKey {
            out.append(CostUsageDayRange.dayKey(from: cursor))
            guard let next = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
            if next <= cursor { break }
            cursor = next
        }
        return out
    }

    private static func listCodexRecentlyModifiedFilesRecursive(
        root: URL,
        modifiedSince: Date,
        checkCancellation: CancellationCheck?) throws -> [URL]
    {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return [] }

        var out: [URL] = []
        while let fileURL = enumerator.nextObject() as? URL {
            try checkCancellation?()
            guard CostUsageLogFile.isCodexSessionLog(fileURL) else { continue }
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
            guard values?.isRegularFile == true else { continue }
            guard let modifiedAt = values?.contentModificationDate, modifiedAt >= modifiedSince else { continue }
            out.append(fileURL)
        }
        return out
    }

    private static func isWithinCodexRoots(fileURL: URL, roots: [URL]) -> Bool {
        let filePath = fileURL.standardizedFileURL.path
        return roots.contains { root in
            let rootPath = root.standardizedFileURL.path
            if filePath == rootPath { return true }
            let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
            return filePath.hasPrefix(prefix)
        }
    }

    private static func listCodexSessionFilesByDatePartition(
        root: URL,
        scanSinceKey: String,
        scanUntilKey: String,
        checkCancellation: CancellationCheck?) throws -> [URL]
    {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        var out: [URL] = []
        var date = Self.parseDayKey(scanSinceKey) ?? Date()
        let untilDate = Self.parseDayKey(scanUntilKey) ?? date

        while date <= untilDate {
            try checkCancellation?()
            let comps = Calendar.current.dateComponents([.year, .month, .day], from: date)
            let y = String(format: "%04d", comps.year ?? 1970)
            let m = String(format: "%02d", comps.month ?? 1)
            let d = String(format: "%02d", comps.day ?? 1)

            let dayDir = root.appendingPathComponent(y, isDirectory: true)
                .appendingPathComponent(m, isDirectory: true)
                .appendingPathComponent(d, isDirectory: true)

            if let items = try? FileManager.default.contentsOfDirectory(
                at: dayDir,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles])
            {
                for item in items where CostUsageLogFile.isCodexSessionLog(item) {
                    try checkCancellation?()
                    out.append(item)
                }
            }

            date = Calendar.current.date(byAdding: .day, value: 1, to: date) ?? untilDate.addingTimeInterval(1)
        }

        return out
    }

    private static func listCodexSessionFilesFlat(
        root: URL,
        scanSinceKey: String,
        scanUntilKey: String,
        checkCancellation: CancellationCheck?) throws -> [URL]
    {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return [] }

        var out: [URL] = []
        for item in items where CostUsageLogFile.isCodexSessionLog(item) {
            try checkCancellation?()
            if let dayKey = Self.dayKeyFromFilename(item.lastPathComponent) {
                if !CostUsageDayRange.isInRange(dayKey: dayKey, since: scanSinceKey, until: scanUntilKey) {
                    continue
                }
            }
            out.append(item)
        }
        return out
    }

    private static func listCodexLegacySessionFilesRecursive(
        root: URL,
        checkCancellation: CancellationCheck?) throws -> [URL]
    {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        let rootPath = root.standardizedFileURL.path
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return [] }

        var out: [URL] = []
        while let item = enumerator.nextObject() as? URL {
            try checkCancellation?()
            if Self.isCodexDatePartitionAncestor(item, rootPath: rootPath) {
                enumerator.skipDescendants()
                continue
            }
            guard CostUsageLogFile.isCodexSessionLog(item) else { continue }
            out.append(item)
        }
        return out
    }

    private static func isCodexDatePartitionAncestor(_ url: URL, rootPath: String) -> Bool {
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(rootPath + "/") else { return false }
        let relative = String(path.dropFirst(rootPath.count + 1))
        let parts = relative.split(separator: "/")
        guard parts.count == 1 else { return false }
        return Self.isDatePartitionComponent(String(parts[0]), length: 4)
    }

    private static let codexFilenameDateRegex = try? NSRegularExpression(pattern: "(\\d{4}-\\d{2}-\\d{2})")

    private static func dayKeyFromFilename(_ filename: String) -> String? {
        guard let regex = self.codexFilenameDateRegex else { return nil }
        let range = NSRange(filename.startIndex..<filename.endIndex, in: filename)
        guard let match = regex.firstMatch(in: filename, range: range) else { return nil }
        guard let matchRange = Range(match.range(at: 1), in: filename) else { return nil }
        return String(filename[matchRange])
    }

    private struct CodexSessionMetadata {
        let sessionId: String?
        let forkedFromId: String?
        let forkTimestamp: String?
        /// A subagent's parent thread. Its own payload id is its session; session_id names the parent.
        var subagentParentId: String? = nil
    }

    private struct CodexTokenCountRecord {
        let timestamp: String
        let model: String?
        let turnID: String?
        let last: CostUsageCodexTotals?
        let total: CostUsageCodexTotals?
    }

    private enum CodexFastLine {
        case sessionMeta(CodexSessionMetadata)
        case turnContext(model: String?)
        case taskStarted(turnID: String?)
        case tokenCount(CodexTokenCountRecord)
    }

    private static let codexJSONFieldCachedInputTokens = Array("cached_input_tokens".utf8)
    private static let codexJSONFieldCacheReadInputTokens = Array("cache_read_input_tokens".utf8)
    private static let codexJSONFieldForkedFromId = Array("forked_from_id".utf8)
    private static let codexJSONFieldForkedFromIdCamel = Array("forkedFromId".utf8)
    private static let codexJSONFieldId = Array("id".utf8)
    private static let codexJSONFieldInfo = Array("info".utf8)
    private static let codexJSONFieldInputTokens = Array("input_tokens".utf8)
    private static let codexJSONFieldLastTokenUsage = Array("last_token_usage".utf8)
    private static let codexJSONFieldModel = Array("model".utf8)
    private static let codexJSONFieldModelName = Array("model_name".utf8)
    private static let codexJSONFieldOutputTokens = Array("output_tokens".utf8)
    private static let codexJSONFieldParentSessionId = Array("parent_session_id".utf8)
    private static let codexJSONFieldParentSessionIdCamel = Array("parentSessionId".utf8)
    private static let codexJSONFieldPayload = Array("payload".utf8)
    private static let codexJSONFieldSessionId = Array("session_id".utf8)
    private static let codexJSONFieldParentThreadId = Array("parent_thread_id".utf8)
    private static let codexJSONFieldSessionIdCamel = Array("sessionId".utf8)
    private static let codexJSONFieldTimestamp = Array("timestamp".utf8)
    private static let codexJSONFieldTotalTokenUsage = Array("total_token_usage".utf8)
    private static let codexJSONFieldTurnId = Array("turn_id".utf8)
    private static let codexJSONFieldTurnIdCamel = Array("turnId".utf8)
    private static let codexJSONFieldType = Array("type".utf8)

    private static func codexForkParentId(from payload: [String: Any]?) -> String? {
        guard let payload else { return nil }
        for key in ["forked_from_id", "forkedFromId", "parent_session_id", "parentSessionId"] {
            guard let value = payload[key] as? String else { continue }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    private static func codexForkParentId(
        from bytes: UnsafeBufferPointer<UInt8>,
        in payloadRange: Range<Int>) -> String?
    {
        for key in [
            self.codexJSONFieldForkedFromId,
            self.codexJSONFieldForkedFromIdCamel,
            self.codexJSONFieldParentSessionId,
            self.codexJSONFieldParentSessionIdCamel,
        ] {
            guard let value = extractJSONByteStringField(key, from: bytes, in: payloadRange, atDepth: 1)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !value.isEmpty
            else { continue }
            return value
        }
        return nil
    }

    private static func codexTurnID(from bytes: UnsafeBufferPointer<UInt8>, in payloadRange: Range<Int>) -> String? {
        for key in [self.codexJSONFieldTurnId, self.codexJSONFieldTurnIdCamel, self.codexJSONFieldId] {
            if let value = extractJSONByteStringField(key, from: bytes, in: payloadRange, atDepth: 1), !value.isEmpty {
                return value
            }
        }
        if let infoRange = extractJSONByteObjectField(codexJSONFieldInfo, from: bytes, in: payloadRange, atDepth: 1) {
            for key in [self.codexJSONFieldTurnId, self.codexJSONFieldTurnIdCamel, self.codexJSONFieldId] {
                if let value = extractJSONByteStringField(key, from: bytes, in: infoRange, atDepth: 1), !value.isEmpty {
                    return value
                }
            }
        }
        return nil
    }

    /// Subagent rollouts carry the parent's session_id and parent_thread_id; their own id is the session.
    private static func codexSubagentParentId(from payload: [String: Any]?) -> String? {
        guard let value = (payload?["parent_thread_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }

    private static func codexSubagentParentId(
        from bytes: UnsafeBufferPointer<UInt8>,
        in payloadRange: Range<Int>) -> String?
    {
        guard let value = extractJSONByteStringField(
            codexJSONFieldParentThreadId, from: bytes, in: payloadRange, atDepth: 1)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !value.isEmpty else { return nil }
        return value
    }

    private static func codexSessionId(payload: [String: Any]?, root: [String: Any]) -> String? {
        if self.codexSubagentParentId(from: payload) != nil, let own = payload?["id"] as? String, !own.isEmpty {
            return own
        }
        return payload?["session_id"] as? String
            ?? payload?["sessionId"] as? String
            ?? payload?["id"] as? String
            ?? root["session_id"] as? String
            ?? root["sessionId"] as? String
            ?? root["id"] as? String
    }

    private static func codexSessionId(
        from bytes: UnsafeBufferPointer<UInt8>,
        in rootRange: Range<Int>,
        payloadRange: Range<Int>?) -> String?
    {
        if let payloadRange, self.codexSubagentParentId(from: bytes, in: payloadRange) != nil,
           let own = extractJSONByteStringField(self.codexJSONFieldId, from: bytes, in: payloadRange, atDepth: 1),
           !own.isEmpty
        {
            return own
        }
        if let payloadRange {
            for key in [self.codexJSONFieldSessionId, self.codexJSONFieldSessionIdCamel, self.codexJSONFieldId] {
                if let value = extractJSONByteStringField(key, from: bytes, in: payloadRange, atDepth: 1),
                   !value.isEmpty
                {
                    return value
                }
            }
        }
        for key in [Self.codexJSONFieldSessionId, Self.codexJSONFieldSessionIdCamel, Self.codexJSONFieldId] {
            if let value = Self.extractJSONByteStringField(key, from: bytes, in: rootRange, atDepth: 1),
               !value.isEmpty
            {
                return value
            }
        }
        return nil
    }

    private static func codexTotals(
        from bytes: UnsafeBufferPointer<UInt8>,
        in objectRange: Range<Int>?) -> CostUsageCodexTotals?
    {
        guard let objectRange else { return nil }
        var input: Int?
        var cachedInput: Int?
        var cacheReadInput: Int?
        var output: Int?
        let limit = objectRange.upperBound
        Self.visitJSONByteObjectFields(in: bytes, range: objectRange) { key, hasEscapes, valueStart in
            guard !hasEscapes else { return nil }
            if input == nil, Self.byteRange(bytes, key, equals: Self.codexJSONFieldInputTokens) {
                if let parsed = Self.parseJSONByteIntAt(in: bytes, start: valueStart, limit: limit) {
                    input = parsed.value
                    return parsed.nextIndex
                }
            } else if cachedInput == nil, Self.byteRange(bytes, key, equals: Self.codexJSONFieldCachedInputTokens) {
                if let parsed = Self.parseJSONByteIntAt(in: bytes, start: valueStart, limit: limit) {
                    cachedInput = parsed.value
                    return parsed.nextIndex
                }
            } else if cacheReadInput == nil, Self.byteRange(bytes, key, equals: Self.codexJSONFieldCacheReadInputTokens) {
                if let parsed = Self.parseJSONByteIntAt(in: bytes, start: valueStart, limit: limit) {
                    cacheReadInput = parsed.value
                    return parsed.nextIndex
                }
            } else if output == nil, Self.byteRange(bytes, key, equals: Self.codexJSONFieldOutputTokens) {
                if let parsed = Self.parseJSONByteIntAt(in: bytes, start: valueStart, limit: limit) {
                    output = parsed.value
                    return parsed.nextIndex
                }
            }
            return nil
        }
        return CostUsageCodexTotals(
            input: max(0, input ?? 0),
            cached: max(0, cachedInput ?? cacheReadInput ?? 0),
            output: max(0, output ?? 0))
    }

    private static func parseCodexFastLine(_ bytes: Data) -> CodexFastLine? {
        bytes.withUnsafeBytes { rawBytes in
            let rawBuffer = rawBytes.bindMemory(to: UInt8.self)
            guard !rawBuffer.isEmpty else { return nil }
            let objectRange = 0..<rawBuffer.count
            let rootLimit = rawBuffer.count

            // Single pass over the top-level object.
            var rootType: String?
            var rootTimestamp: String?
            var rootModel: String?
            var payloadRange: Range<Int>?

            Self.visitJSONByteObjectFields(in: rawBuffer, range: objectRange) { key, hasEscapes, valueStart in
                guard !hasEscapes else { return nil }
                if rootType == nil, Self.byteRange(rawBuffer, key, equals: Self.codexJSONFieldType) {
                    if let parsed = Self.parseJSONByteStringAt(in: rawBuffer, start: valueStart, limit: rootLimit) {
                        rootType = parsed.value
                        return parsed.nextIndex
                    }
                } else if rootTimestamp == nil, Self.byteRange(rawBuffer, key, equals: Self.codexJSONFieldTimestamp) {
                    if let parsed = Self.parseJSONByteStringAt(in: rawBuffer, start: valueStart, limit: rootLimit) {
                        rootTimestamp = parsed.value
                        return parsed.nextIndex
                    }
                } else if payloadRange == nil, Self.byteRange(rawBuffer, key, equals: Self.codexJSONFieldPayload) {
                    if let parsed = Self.parseJSONByteObjectAt(in: rawBuffer, start: valueStart, limit: rootLimit) {
                        payloadRange = parsed.range
                        return parsed.nextIndex
                    }
                } else if rootModel == nil, Self.byteRange(rawBuffer, key, equals: Self.codexJSONFieldModel) {
                    if let parsed = Self.parseJSONByteStringAt(in: rawBuffer, start: valueStart, limit: rootLimit) {
                        rootModel = parsed.value
                        return parsed.nextIndex
                    }
                }
                return nil
            }

            guard let type = rootType else { return nil }

            switch type {
            case "session_meta":
                return .sessionMeta(CodexSessionMetadata(
                    sessionId: Self.codexSessionId(from: rawBuffer, in: objectRange, payloadRange: payloadRange),
                    forkedFromId: payloadRange.flatMap { Self.codexForkParentId(from: rawBuffer, in: $0) },
                    forkTimestamp: payloadRange.flatMap {
                        Self.extractJSONByteStringField(
                            Self.codexJSONFieldTimestamp,
                            from: rawBuffer,
                            in: $0,
                            atDepth: 1)
                    } ?? rootTimestamp,
                    subagentParentId: payloadRange.flatMap { Self.codexSubagentParentId(from: rawBuffer, in: $0) }))

            case "turn_context":
                guard let payloadRange else { return .turnContext(model: nil) }
                let model = Self.extractJSONByteStringField(
                    Self.codexJSONFieldModel,
                    from: rawBuffer,
                    in: payloadRange,
                    atDepth: 1)
                    ?? Self.extractJSONByteStringField(
                        Self.codexJSONFieldModelName,
                        from: rawBuffer,
                        in: payloadRange,
                        atDepth: 1)
                    ?? Self.extractJSONByteObjectField(
                        Self.codexJSONFieldInfo,
                        from: rawBuffer,
                        in: payloadRange,
                        atDepth: 1).flatMap {
                        Self.extractJSONByteStringField(
                            Self.codexJSONFieldModel,
                            from: rawBuffer,
                            in: $0,
                            atDepth: 1)
                            ?? Self.extractJSONByteStringField(
                                Self.codexJSONFieldModelName,
                                from: rawBuffer,
                                in: $0,
                                atDepth: 1)
                    }
                return .turnContext(model: model)

            case "event_msg":
                guard let payloadRange else { return nil }
                let payloadLimit = payloadRange.upperBound
                var payloadType: String?
                var infoRange: Range<Int>?
                var payloadModel: String?
                var payloadTurnId: String?
                var payloadTurnIdCamel: String?
                var payloadId: String?

                Self.visitJSONByteObjectFields(in: rawBuffer, range: payloadRange) { key, hasEscapes, valueStart in
                    guard !hasEscapes else { return nil }
                    if payloadType == nil, Self.byteRange(rawBuffer, key, equals: Self.codexJSONFieldType) {
                        if let parsed = Self.parseJSONByteStringAt(in: rawBuffer, start: valueStart, limit: payloadLimit) {
                            payloadType = parsed.value
                            return parsed.nextIndex
                        }
                    } else if infoRange == nil, Self.byteRange(rawBuffer, key, equals: Self.codexJSONFieldInfo) {
                        if let parsed = Self.parseJSONByteObjectAt(in: rawBuffer, start: valueStart, limit: payloadLimit) {
                            infoRange = parsed.range
                            return parsed.nextIndex
                        }
                    } else if payloadModel == nil, Self.byteRange(rawBuffer, key, equals: Self.codexJSONFieldModel) {
                        if let parsed = Self.parseJSONByteStringAt(in: rawBuffer, start: valueStart, limit: payloadLimit) {
                            payloadModel = parsed.value
                            return parsed.nextIndex
                        }
                    } else if payloadTurnId == nil, Self.byteRange(rawBuffer, key, equals: Self.codexJSONFieldTurnId) {
                        if let parsed = Self.parseJSONByteStringAt(in: rawBuffer, start: valueStart, limit: payloadLimit) {
                            payloadTurnId = parsed.value
                            return parsed.nextIndex
                        }
                    } else if payloadTurnIdCamel == nil, Self.byteRange(rawBuffer, key, equals: Self.codexJSONFieldTurnIdCamel) {
                        if let parsed = Self.parseJSONByteStringAt(in: rawBuffer, start: valueStart, limit: payloadLimit) {
                            payloadTurnIdCamel = parsed.value
                            return parsed.nextIndex
                        }
                    } else if payloadId == nil, Self.byteRange(rawBuffer, key, equals: Self.codexJSONFieldId) {
                        if let parsed = Self.parseJSONByteStringAt(in: rawBuffer, start: valueStart, limit: payloadLimit) {
                            payloadId = parsed.value
                            return parsed.nextIndex
                        }
                    }
                    return nil
                }

                guard let payloadType else { return nil }

                if payloadType == "task_started" {
                    let turnID = payloadTurnId ?? payloadTurnIdCamel ?? payloadId
                        ?? infoRange.flatMap { Self.codexTurnID(from: rawBuffer, in: $0) }
                    return .taskStarted(turnID: turnID)
                }

                guard payloadType == "token_count",
                      let timestamp = rootTimestamp,
                      let infoRange
                else { return nil }

                let infoLimit = infoRange.upperBound
                var infoModel: String?
                var infoModelName: String?
                var infoTurnId: String?
                var infoTurnIdCamel: String?
                var infoId: String?
                var totalRange: Range<Int>?
                var lastRange: Range<Int>?

                Self.visitJSONByteObjectFields(in: rawBuffer, range: infoRange) { key, hasEscapes, valueStart in
                    guard !hasEscapes else { return nil }
                    if totalRange == nil, Self.byteRange(rawBuffer, key, equals: Self.codexJSONFieldTotalTokenUsage) {
                        if let parsed = Self.parseJSONByteObjectAt(in: rawBuffer, start: valueStart, limit: infoLimit) {
                            totalRange = parsed.range
                            return parsed.nextIndex
                        }
                    } else if lastRange == nil, Self.byteRange(rawBuffer, key, equals: Self.codexJSONFieldLastTokenUsage) {
                        if let parsed = Self.parseJSONByteObjectAt(in: rawBuffer, start: valueStart, limit: infoLimit) {
                            lastRange = parsed.range
                            return parsed.nextIndex
                        }
                    } else if infoModel == nil, Self.byteRange(rawBuffer, key, equals: Self.codexJSONFieldModel) {
                        if let parsed = Self.parseJSONByteStringAt(in: rawBuffer, start: valueStart, limit: infoLimit) {
                            infoModel = parsed.value
                            return parsed.nextIndex
                        }
                    } else if infoModelName == nil, Self.byteRange(rawBuffer, key, equals: Self.codexJSONFieldModelName) {
                        if let parsed = Self.parseJSONByteStringAt(in: rawBuffer, start: valueStart, limit: infoLimit) {
                            infoModelName = parsed.value
                            return parsed.nextIndex
                        }
                    } else if infoTurnId == nil, Self.byteRange(rawBuffer, key, equals: Self.codexJSONFieldTurnId) {
                        if let parsed = Self.parseJSONByteStringAt(in: rawBuffer, start: valueStart, limit: infoLimit) {
                            infoTurnId = parsed.value
                            return parsed.nextIndex
                        }
                    } else if infoTurnIdCamel == nil, Self.byteRange(rawBuffer, key, equals: Self.codexJSONFieldTurnIdCamel) {
                        if let parsed = Self.parseJSONByteStringAt(in: rawBuffer, start: valueStart, limit: infoLimit) {
                            infoTurnIdCamel = parsed.value
                            return parsed.nextIndex
                        }
                    } else if infoId == nil, Self.byteRange(rawBuffer, key, equals: Self.codexJSONFieldId) {
                        if let parsed = Self.parseJSONByteStringAt(in: rawBuffer, start: valueStart, limit: infoLimit) {
                            infoId = parsed.value
                            return parsed.nextIndex
                        }
                    }
                    return nil
                }

                let model = infoModel ?? infoModelName ?? payloadModel ?? rootModel
                let turnID = payloadTurnId ?? payloadTurnIdCamel ?? payloadId ?? infoTurnId ?? infoTurnIdCamel ?? infoId
                let total = Self.codexTotals(from: rawBuffer, in: totalRange)
                let last = Self.codexTotals(from: rawBuffer, in: lastRange)
                return .tokenCount(CodexTokenCountRecord(
                    timestamp: timestamp,
                    model: model,
                    turnID: turnID,
                    last: last,
                    total: total))

            default:
                return nil
            }
        }
    }

    private static func parseCodexSessionMetadata(
        fileURL: URL,
        checkCancellation: CancellationCheck? = nil) throws -> CodexSessionMetadata?
    {
        let handle: CostUsageLogFile.Reader
        do {
            handle = try CostUsageLogFile.Reader(url: fileURL)
        } catch {
            self.log.warning(
                "Codex cost usage failed to open session file for session id parsing",
                metadata: ["path": fileURL.path, "error": error.localizedDescription])
            return nil
        }
        defer { handle.close() }

        var buffer = Data()
        let newline = Data([0x0A])
        let maxMetadataLineBytes = 512 * 1024

        func parseSessionMetadata(from lineData: Data, isUnterminated: Bool = false) -> CodexSessionMetadata? {
            guard !lineData.isEmpty else { return nil }
            if !isUnterminated, case let .sessionMeta(metadata) = Self.parseCodexFastLine(lineData) {
                return metadata
            }
            return autoreleasepool {
                guard let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any]
                else { return nil }
                guard obj["type"] as? String == "session_meta" else { return nil }
                let payload = obj["payload"] as? [String: Any]
                return CodexSessionMetadata(
                    sessionId: Self.codexSessionId(payload: payload, root: obj),
                    forkedFromId: Self.codexForkParentId(from: payload),
                    forkTimestamp: payload?["timestamp"] as? String
                        ?? obj["timestamp"] as? String,
                    subagentParentId: Self.codexSubagentParentId(from: payload))
            }
        }

        do {
            while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
                try checkCancellation?()
                buffer.append(chunk)
                if buffer.count > maxMetadataLineBytes,
                   buffer.range(of: newline) == nil
                {
                    return nil
                }
                while let newlineRange = buffer.range(of: newline) {
                    let lineData = buffer.subdata(in: 0..<newlineRange.lowerBound)
                    buffer.removeSubrange(0..<newlineRange.upperBound)
                    guard lineData.count <= maxMetadataLineBytes else { return nil }
                    if let metadata = parseSessionMetadata(from: lineData) {
                        return metadata
                    }
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            self.log.warning(
                "Codex cost usage failed while reading session file for session id parsing",
                metadata: ["path": fileURL.path, "error": error.localizedDescription])
            return nil
        }

        return parseSessionMetadata(from: buffer, isUnterminated: true)
    }

    private static func parseCodexTokenSnapshots(
        fileURL: URL,
        checkCancellation: CancellationCheck? = nil) throws -> (
        sessionId: String?,
        snapshots: [CodexTimestampedTotals])
    {
        var sessionId: String?
        var previousTotals: CostUsageCodexTotals?
        var rawTotalsBaseline: CostUsageCodexTotals?
        var sawDivergentTotals = false
        var snapshots: [CodexTimestampedTotals] = []
        var warnedAboutUnparsedTimestamp = false

        func parsedSnapshotDate(timestamp: String) -> Date? {
            let date = Self.dateFromTimestamp(timestamp)
            if date == nil, !warnedAboutUnparsedTimestamp {
                warnedAboutUnparsedTimestamp = true
                self.log.warning(
                    "Codex cost usage could not parse parent token snapshot timestamp; "
                        + "falling back to lexical comparison",
                    metadata: ["path": fileURL.path, "timestamp": timestamp])
            }
            return date
        }

        func appendSnapshot(timestamp: String, last: CostUsageCodexTotals?, total: CostUsageCodexTotals?) {
            if let last {
                let rawDelta = last
                let base = previousTotals ?? .init(input: 0, cached: 0, output: 0)
                var countedDelta = rawDelta

                if let total {
                    let rawTotals = total
                    let totalDelta = Self.codexTotalDelta(from: rawTotalsBaseline, to: rawTotals)
                    if Self.codexShouldPreferTotalDelta(
                        rawBaseline: rawTotalsBaseline,
                        currentTotal: rawTotals,
                        totalDelta: totalDelta,
                        lastDelta: rawDelta,
                        sawDivergentTotals: sawDivergentTotals)
                    {
                        countedDelta = totalDelta
                    }
                    let next = Self.codexAddTotals(base, countedDelta)
                    previousTotals = next
                    rawTotalsBaseline = rawTotals
                    if !Self.codexTotalsEqual(rawTotals, next) {
                        sawDivergentTotals = true
                    }
                } else {
                    let next = Self.codexAddTotals(base, countedDelta)
                    previousTotals = next
                    rawTotalsBaseline = next
                }

                snapshots.append(CodexTimestampedTotals(
                    timestamp: timestamp,
                    date: parsedSnapshotDate(timestamp: timestamp),
                    totals: previousTotals ?? base))
            } else if let total {
                let next = total
                let delta = sawDivergentTotals
                    ? Self.codexDivergentTotalDelta(
                        rawBaseline: rawTotalsBaseline,
                        countedBaseline: previousTotals,
                        current: next)
                    : Self.codexTotalDelta(from: rawTotalsBaseline, to: next)
                let base = previousTotals ?? .init(input: 0, cached: 0, output: 0)
                let countedTotals = Self.codexAddTotals(base, delta)
                previousTotals = countedTotals
                rawTotalsBaseline = next
                if !Self.codexTotalsEqual(next, countedTotals) {
                    sawDivergentTotals = true
                }
                snapshots.append(CodexTimestampedTotals(
                    timestamp: timestamp,
                    date: parsedSnapshotDate(timestamp: timestamp),
                    totals: countedTotals))
            }
        }

        do {
            _ = try CostUsageJsonl.scan(
                fileURL: fileURL,
                maxLineBytes: 512 * 1024,
                prefixBytes: 512 * 1024,
                checkCancellation: checkCancellation,
                onLine: { line in
                    guard !line.bytes.isEmpty, !line.wasTruncated else { return }
                    if !line.isUnterminated, let fastLine = Self.parseCodexFastLine(line.bytes) {
                        switch fastLine {
                        case let .sessionMeta(metadata):
                            if sessionId == nil {
                                sessionId = metadata.sessionId
                            }
                        case let .tokenCount(record):
                            appendSnapshot(timestamp: record.timestamp, last: record.last, total: record.total)
                        case .turnContext, .taskStarted:
                            break
                        }
                        return
                    }

                    autoreleasepool {
                        guard let obj = (try? JSONSerialization.jsonObject(with: line.bytes)) as? [String: Any]
                        else { return }

                        if obj["type"] as? String == "session_meta" {
                            let payload = obj["payload"] as? [String: Any]
                            if sessionId == nil {
                                sessionId = Self.codexSessionId(payload: payload, root: obj)
                            }
                            return
                        }

                        guard obj["type"] as? String == "event_msg" else { return }
                        guard let payload = obj["payload"] as? [String: Any] else { return }
                        guard payload["type"] as? String == "token_count" else { return }
                        guard let info = payload["info"] as? [String: Any] else { return }
                        guard let timestamp = obj["timestamp"] as? String else { return }

                        func toInt(_ value: Any?) -> Int {
                            if let number = value as? NSNumber { return number.intValue }
                            return 0
                        }

                        let total = (info["total_token_usage"] as? [String: Any]).map {
                            CostUsageCodexTotals(
                                input: toInt($0["input_tokens"]),
                                cached: toInt($0["cached_input_tokens"] ?? $0["cache_read_input_tokens"]),
                                output: toInt($0["output_tokens"]))
                        }
                        let last = (info["last_token_usage"] as? [String: Any]).map {
                            CostUsageCodexTotals(
                                input: max(0, toInt($0["input_tokens"])),
                                cached: max(0, toInt($0["cached_input_tokens"] ?? $0["cache_read_input_tokens"])),
                                output: max(0, toInt($0["output_tokens"])))
                        }
                        appendSnapshot(timestamp: timestamp, last: last, total: total)
                    }
                })
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            self.log.warning(
                "Codex cost usage failed while scanning parent token snapshots",
                metadata: ["path": fileURL.path, "error": error.localizedDescription])
        }

        return (sessionId, snapshots)
    }

    static func parseCodexFile(
        fileURL: URL,
        range: CostUsageDayRange,
        startOffset: Int64 = 0,
        initialModel: String? = nil,
        initialTotals: CostUsageCodexTotals? = nil,
        initialRawTotalsBaseline: CostUsageCodexTotals? = nil,
        initialHasDivergentTotals: Bool = false,
        initialCodexTurnID: String? = nil,
        inheritedTotalsResolver: ((String, String) -> CodexForkBaseline)? = nil) -> CodexParseResult
    {
        let throwingResolver: ((String, String) throws -> CodexForkBaseline)? = inheritedTotalsResolver
            .map { resolver in
                { sessionId, timestamp in resolver(sessionId, timestamp) }
            }
        return (
            try? Self.parseCodexFileCancellable(
                fileURL: fileURL,
                range: range,
                startOffset: startOffset,
                initialModel: initialModel,
                initialTotals: initialTotals,
                initialRawTotalsBaseline: initialRawTotalsBaseline,
                initialHasDivergentTotals: initialHasDivergentTotals,
                initialCodexTurnID: initialCodexTurnID,
                inheritedTotalsResolver: throwingResolver,
                checkCancellation: nil)) ?? CodexParseResult(
            days: [:],
            parsedBytes: startOffset,
            lastModel: initialModel,
            lastTotals: initialTotals,
            lastCountedTotals: initialTotals,
            lastRawTotalsBaseline: initialRawTotalsBaseline,
            hasDivergentTotals: initialHasDivergentTotals,
            lastCodexTurnID: initialCodexTurnID,
            sessionId: nil,
            forkedFromId: nil,
            rows: [])
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    static func parseCodexFileCancellable(
        fileURL: URL,
        range: CostUsageDayRange,
        startOffset: Int64 = 0,
        initialModel: String? = nil,
        initialTotals: CostUsageCodexTotals? = nil,
        initialRawTotalsBaseline: CostUsageCodexTotals? = nil,
        initialHasDivergentTotals: Bool = false,
        initialCodexTurnID: String? = nil,
        inheritedTotalsResolver: ((String, String) throws -> CodexForkBaseline)? = nil,
        checkCancellation: CancellationCheck? = nil) throws -> CodexParseResult
    {
        var currentModel = initialModel
        var previousTotals = initialTotals
        var sessionId: String?
        var rolloutTimestamp: String?
        var forkedFromId: String?
        var subagentParentId: String?
        var inheritedTotals: CostUsageCodexTotals?
        var remainingInheritedTotals: CostUsageCodexTotals?
        var forkBaselineResolved = false
        var hasUnresolvedForkBaseline = false
        var unresolvedForkTotalWatermark: CostUsageCodexTotals?
        var currentTurnID = initialCodexTurnID
        var rawTotalsBaseline = initialRawTotalsBaseline ?? initialTotals
        var sawDivergentTotals = initialHasDivergentTotals
        var deferredError: Error?
        var hasEarlierUsage = false
        var hasLaterUsage = false
        var readToEnd = true

        var days: [String: [String: [Int]]] = [:]
        var rows: [CodexUsageRow] = []
        var dayCache = LocalDayKeyCache()
        var normalizedModelCache: [String: String] = [:]

        func normalizedCodexModel(_ raw: String) -> String {
            if let cached = normalizedModelCache[raw] { return cached }
            let resolved = CostUsagePricing.normalizeCodexModel(raw)
            normalizedModelCache[raw] = resolved
            return resolved
        }

        func add(dayKey: String, model normModel: String, input: Int, cached: Int, output: Int) {
            if dayKey < range.scanSinceKey {
                hasEarlierUsage = true
                return
            }
            if dayKey > range.scanUntilKey {
                hasLaterUsage = true
                return
            }

            var dayModels = days[dayKey] ?? [:]
            var packed = dayModels[normModel] ?? [0, 0, 0]
            packed[0] = (packed[safe: 0] ?? 0) + input
            packed[1] = (packed[safe: 1] ?? 0) + cached
            packed[2] = (packed[safe: 2] ?? 0) + output
            dayModels[normModel] = packed
            days[dayKey] = dayModels
        }

        func resolveForkBaseline(parentSessionId: String, forkedAt: String) throws {
            guard !forkBaselineResolved else { return }
            guard let inheritedTotalsResolver else { return }
            forkBaselineResolved = true
            switch try inheritedTotalsResolver(parentSessionId, forkedAt) {
            case let .resolved(totals):
                inheritedTotals = totals
                remainingInheritedTotals = totals
                hasUnresolvedForkBaseline = false
            case .unresolved:
                hasUnresolvedForkBaseline = true
            }
        }

        /// A subagent may open with its parent's cumulative totals. Whatever its first request's total
        /// holds beyond that request's own usage is inherited. A first event whose usage equals its total
        /// is a replay of the parent only when the parent had reached exactly that total by then.
        /// Only a child that inherits counts as a fork; a fresh child keeps ordinary accounting.
        /// Its forkedFromId also keeps it out of incremental appends, which cannot carry the baseline.
        func adoptSubagentBaseline(
            timestamp: String,
            total: CostUsageCodexTotals?,
            last: CostUsageCodexTotals?) throws
        {
            guard let parent = subagentParentId, forkedFromId == nil, previousTotals == nil, let total else { return }
            let none = CostUsageCodexTotals(input: 0, cached: 0, output: 0)
            var inherited = last.map { Self.codexTotalDelta(from: $0, to: total) } ?? none
            if Self.codexTotalsEqual(inherited, none),
               let inheritedTotalsResolver,
               case let .resolved(parentTotals?) = try inheritedTotalsResolver(parent, timestamp),
               Self.codexTotalsEqual(parentTotals, total)
            {
                inherited = total
            }
            guard !Self.codexTotalsEqual(inherited, none) else { return }
            inheritedTotals = inherited
            remainingInheritedTotals = nil
            forkedFromId = parent
            forkBaselineResolved = true
            hasUnresolvedForkBaseline = false
        }

        func handleSessionMetadata(_ metadata: CodexSessionMetadata) throws {
            rolloutTimestamp = rolloutTimestamp ?? metadata.forkTimestamp
            if sessionId == nil {
                sessionId = metadata.sessionId
            }
            if subagentParentId == nil {
                subagentParentId = metadata.subagentParentId
            }
            if forkedFromId == nil {
                forkedFromId = metadata.forkedFromId
            }
            if let forkedFromId {
                try resolveForkBaseline(parentSessionId: forkedFromId, forkedAt: metadata.forkTimestamp ?? "")
            }
        }

        // swiftlint:disable:next function_body_length
        func handleTokenCount(_ record: CodexTokenCountRecord) throws {
            guard let dayKey = Self.dayKeyFromTimestamp(record.timestamp, dayCache: &dayCache)
            else { return }

            let model = currentModel ?? record.model ?? "gpt-5"
            let total = record.total
            let last = record.last
            try adoptSubagentBaseline(timestamp: record.timestamp, total: total, last: last)

            var deltaInput = 0
            var deltaCached = 0
            var deltaOutput = 0

            func adjustedLastDelta(_ rawDelta: CostUsageCodexTotals) -> CostUsageCodexTotals {
                guard var remaining = remainingInheritedTotals else { return rawDelta }

                let adjusted = CostUsageCodexTotals(
                    input: max(0, rawDelta.input - remaining.input),
                    cached: max(0, rawDelta.cached - remaining.cached),
                    output: max(0, rawDelta.output - remaining.output))

                remaining.input = max(0, remaining.input - rawDelta.input)
                remaining.cached = max(0, remaining.cached - rawDelta.cached)
                remaining.output = max(0, remaining.output - rawDelta.output)
                remainingInheritedTotals = if remaining.input == 0, remaining.cached == 0,
                                              remaining.output == 0
                {
                    nil
                } else {
                    remaining
                }

                return adjusted
            }

            let handledUnresolvedForkTotal = hasUnresolvedForkBaseline && total != nil
            if hasUnresolvedForkBaseline, let total {
                let currentRawTotals = total
                defer {
                    unresolvedForkTotalWatermark = currentRawTotals
                }
                guard let last,
                      let watermark = unresolvedForkTotalWatermark
                else {
                    return
                }

                let rawLastDelta = last
                let rawTotalDelta = Self.codexTotalDelta(from: watermark, to: currentRawTotals)
                let adjustedDelta = Self.codexMinTotals(rawLastDelta, rawTotalDelta)
                deltaInput = adjustedDelta.input
                deltaCached = adjustedDelta.cached
                deltaOutput = adjustedDelta.output
                let prev = previousTotals ?? .init(input: 0, cached: 0, output: 0)
                previousTotals = Self.codexAddTotals(prev, adjustedDelta)
                rawTotalsBaseline = previousTotals
            }

            if !handledUnresolvedForkTotal,
               let total,
               forkedFromId != nil,
               !hasUnresolvedForkBaseline
            {
                let rawTotals = total
                let currentTotals: CostUsageCodexTotals = if let inheritedTotals {
                    CostUsageCodexTotals(
                        input: max(0, rawTotals.input - inheritedTotals.input),
                        cached: max(0, rawTotals.cached - inheritedTotals.cached),
                        output: max(0, rawTotals.output - inheritedTotals.output))
                } else {
                    rawTotals
                }
                let delta = sawDivergentTotals
                    ? Self.codexDivergentTotalDelta(
                        rawBaseline: rawTotalsBaseline,
                        countedBaseline: previousTotals,
                        current: currentTotals)
                    : Self.codexTotalDelta(from: rawTotalsBaseline, to: currentTotals)
                deltaInput = delta.input
                deltaCached = delta.cached
                deltaOutput = delta.output
                let prev = previousTotals ?? .init(input: 0, cached: 0, output: 0)
                previousTotals = Self.codexAddTotals(prev, delta)
                rawTotalsBaseline = currentTotals
                if !Self.codexTotalsEqual(rawTotalsBaseline, previousTotals) {
                    sawDivergentTotals = true
                }
                remainingInheritedTotals = nil
            } else if !handledUnresolvedForkTotal, let last {
                let rawDelta = last
                let hadRemainingInheritedTotals = remainingInheritedTotals != nil
                var adjustedDelta = adjustedLastDelta(rawDelta)
                deltaInput = adjustedDelta.input
                deltaCached = adjustedDelta.cached
                deltaOutput = adjustedDelta.output
                let prev = previousTotals ?? .init(input: 0, cached: 0, output: 0)

                if let total, !hasUnresolvedForkBaseline {
                    let rawTotals = total
                    let currentTotals: CostUsageCodexTotals = if let inheritedTotals {
                        CostUsageCodexTotals(
                            input: max(0, rawTotals.input - inheritedTotals.input),
                            cached: max(0, rawTotals.cached - inheritedTotals.cached),
                            output: max(0, rawTotals.output - inheritedTotals.output))
                    } else {
                        rawTotals
                    }
                    let totalDelta = Self.codexTotalDelta(from: rawTotalsBaseline, to: currentTotals)
                    if !hadRemainingInheritedTotals,
                       Self.codexShouldPreferTotalDelta(
                           rawBaseline: rawTotalsBaseline,
                           currentTotal: currentTotals,
                           totalDelta: totalDelta,
                           lastDelta: rawDelta,
                           sawDivergentTotals: sawDivergentTotals)
                    {
                        adjustedDelta = totalDelta
                        deltaInput = adjustedDelta.input
                        deltaCached = adjustedDelta.cached
                        deltaOutput = adjustedDelta.output
                        remainingInheritedTotals = nil
                    }
                    let countedTotals = Self.codexAddTotals(prev, adjustedDelta)
                    previousTotals = countedTotals
                    rawTotalsBaseline = currentTotals
                    if !Self.codexTotalsEqual(currentTotals, countedTotals) {
                        sawDivergentTotals = true
                    }
                } else {
                    let countedTotals = Self.codexAddTotals(prev, adjustedDelta)
                    previousTotals = countedTotals
                    rawTotalsBaseline = countedTotals
                }
            } else if !handledUnresolvedForkTotal, let total {
                let rawTotals = total

                let currentTotals: CostUsageCodexTotals = if let inheritedTotals {
                    CostUsageCodexTotals(
                        input: max(0, rawTotals.input - inheritedTotals.input),
                        cached: max(0, rawTotals.cached - inheritedTotals.cached),
                        output: max(0, rawTotals.output - inheritedTotals.output))
                } else {
                    rawTotals
                }

                let delta = sawDivergentTotals
                    ? Self.codexDivergentTotalDelta(
                        rawBaseline: rawTotalsBaseline,
                        countedBaseline: previousTotals,
                        current: currentTotals)
                    : Self.codexTotalDelta(from: rawTotalsBaseline, to: currentTotals)
                deltaInput = delta.input
                deltaCached = delta.cached
                deltaOutput = delta.output
                let prev = previousTotals ?? .init(input: 0, cached: 0, output: 0)
                previousTotals = Self.codexAddTotals(prev, delta)
                rawTotalsBaseline = currentTotals
                if !Self.codexTotalsEqual(rawTotalsBaseline, previousTotals) {
                    sawDivergentTotals = true
                }
                remainingInheritedTotals = nil
            } else if !handledUnresolvedForkTotal {
                return
            }

            if deltaInput == 0, deltaCached == 0, deltaOutput == 0 { return }
            let cachedClamp = min(deltaCached, deltaInput)
            let normModel = normalizedCodexModel(model)
            add(
                dayKey: dayKey,
                model: normModel,
                input: deltaInput,
                cached: cachedClamp,
                output: deltaOutput)
            if CostUsageDayRange.isInRange(
                dayKey: dayKey,
                since: range.scanSinceKey,
                until: range.scanUntilKey)
            {
                rows.append(CodexUsageRow(
                    day: dayKey,
                    model: normModel,
                    turnID: record.turnID ?? currentTurnID,
                    input: deltaInput,
                    cached: cachedClamp,
                    output: deltaOutput))
            }
        }

        func handleFastLine(_ fastLine: CodexFastLine) throws {
            switch fastLine {
            case let .sessionMeta(metadata):
                try handleSessionMetadata(metadata)
            case let .turnContext(model):
                if let model {
                    currentModel = model
                }
            case let .taskStarted(turnID):
                currentTurnID = turnID
            case let .tokenCount(record):
                try handleTokenCount(record)
            }
        }

        let maxLineBytes = 256 * 1024
        let prefixBytes = maxLineBytes

        if startOffset == 0,
           let metadata = try Self.parseCodexSessionMetadata(
               fileURL: fileURL,
               checkCancellation: checkCancellation)
        {
            sessionId = metadata.sessionId
            rolloutTimestamp = metadata.forkTimestamp
            forkedFromId = metadata.forkedFromId
            subagentParentId = metadata.subagentParentId
            if let forkedFromId = metadata.forkedFromId,
               inheritedTotals == nil
            {
                let forkedAt = metadata.forkTimestamp ?? ""
                try resolveForkBaseline(parentSessionId: forkedFromId, forkedAt: forkedAt)
            }
        }

        var parsedBytes: Int64
        do {
            parsedBytes = try CostUsageJsonl.scan(
                fileURL: fileURL,
                offset: startOffset,
                maxLineBytes: maxLineBytes,
                prefixBytes: prefixBytes,
                checkCancellation: checkCancellation,
                onLine: { line in
                    if deferredError != nil { return }
                    guard !line.bytes.isEmpty else { return }
                    if line.wasTruncated {
                        // `turn_context` can carry very large prompts, but its model usually appears near the start.
                        if let model = Self.extractCodexTurnContextModel(from: line.bytes) {
                            currentModel = model
                        }
                        return
                    }

                    guard
                        line.bytes.containsAscii(#""type":"event_msg""#)
                        || line.bytes.containsAscii(#""type":"turn_context""#)
                        || line.bytes.containsAscii(#""type":"session_meta""#)
                    else { return }

                    if line.bytes.containsAscii(#""type":"event_msg""#),
                       !line.bytes.containsAscii(#""token_count""#),
                       !line.bytes.containsAscii(#""task_started""#)
                    {
                        return
                    }

                    // At EOF a record may still be in flight. The fast parser can extract fields
                    // from a prefix, so require the whole JSON object for an unterminated line.
                    if !line.isUnterminated, let fastLine = Self.parseCodexFastLine(line.bytes) {
                        do {
                            try handleFastLine(fastLine)
                        } catch {
                            deferredError = error
                        }
                        return
                    }

                    autoreleasepool {
                        guard
                            let obj = (try? JSONSerialization.jsonObject(with: line.bytes)) as? [String: Any],
                            let type = obj["type"] as? String
                        else { return }

                        if type == "session_meta" {
                            let payload = obj["payload"] as? [String: Any]
                            rolloutTimestamp = rolloutTimestamp ?? payload?["timestamp"] as? String
                                ?? obj["timestamp"] as? String
                            if sessionId == nil {
                                sessionId = Self.codexSessionId(payload: payload, root: obj)
                            }
                            if subagentParentId == nil {
                                subagentParentId = Self.codexSubagentParentId(from: payload)
                            }
                            if forkedFromId == nil {
                                forkedFromId = Self.codexForkParentId(from: payload)
                            }
                            if let forkedFromId {
                                let forkedAt = payload?["timestamp"] as? String
                                    ?? obj["timestamp"] as? String
                                    ?? ""
                                do {
                                    try resolveForkBaseline(parentSessionId: forkedFromId, forkedAt: forkedAt)
                                } catch {
                                    deferredError = error
                                    return
                                }
                            }
                            return
                        }

                        guard let tsText = obj["timestamp"] as? String else { return }
                        guard let dayKey = Self.dayKeyFromTimestamp(tsText) ?? Self.dayKeyFromParsedISO(tsText)
                        else { return }

                        if type == "turn_context" {
                            if let payload = obj["payload"] as? [String: Any] {
                                if let model = payload["model"] as? String {
                                    currentModel = model
                                } else if let info = payload["info"] as? [String: Any],
                                          let model = info["model"] as? String
                                {
                                    currentModel = model
                                }
                            }
                            return
                        }

                        guard type == "event_msg" else { return }
                        guard let payload = obj["payload"] as? [String: Any] else { return }
                        if (payload["type"] as? String) == "task_started" {
                            currentTurnID = Self.codexTurnID(from: payload)
                            return
                        }
                        guard (payload["type"] as? String) == "token_count" else { return }

                        let info = payload["info"] as? [String: Any]
                        let modelFromInfo = info?["model"] as? String
                            ?? info?["model_name"] as? String
                            ?? payload["model"] as? String
                            ?? obj["model"] as? String
                        let model = currentModel ?? modelFromInfo ?? "gpt-5"

                        func toInt(_ v: Any?) -> Int {
                            if let n = v as? NSNumber { return n.intValue }
                            return 0
                        }

                        func tokenTotals(_ usage: [String: Any]) -> CostUsageCodexTotals {
                            CostUsageCodexTotals(
                                input: max(0, toInt(usage["input_tokens"])),
                                cached: max(0, toInt(usage["cached_input_tokens"] ?? usage["cache_read_input_tokens"])),
                                output: max(0, toInt(usage["output_tokens"])))
                        }

                        let total = (info?["total_token_usage"] as? [String: Any])
                        let last = (info?["last_token_usage"] as? [String: Any])
                        do {
                            try adoptSubagentBaseline(
                                timestamp: tsText,
                                total: total.map(tokenTotals),
                                last: last.map(tokenTotals))
                        } catch {
                            deferredError = error
                            return
                        }

                        var deltaInput = 0
                        var deltaCached = 0
                        var deltaOutput = 0

                        func adjustedLastDelta(_ rawDelta: CostUsageCodexTotals) -> CostUsageCodexTotals {
                            guard var remaining = remainingInheritedTotals else { return rawDelta }

                            let adjusted = CostUsageCodexTotals(
                                input: max(0, rawDelta.input - remaining.input),
                                cached: max(0, rawDelta.cached - remaining.cached),
                                output: max(0, rawDelta.output - remaining.output))

                            remaining.input = max(0, remaining.input - rawDelta.input)
                            remaining.cached = max(0, remaining.cached - rawDelta.cached)
                            remaining.output = max(0, remaining.output - rawDelta.output)
                            remainingInheritedTotals = if remaining.input == 0, remaining.cached == 0,
                                                          remaining.output == 0
                            {
                                nil
                            } else {
                                remaining
                            }

                            return adjusted
                        }

                        let handledUnresolvedForkTotal = hasUnresolvedForkBaseline && total != nil
                        if hasUnresolvedForkBaseline, let total {
                            let currentRawTotals = tokenTotals(total)
                            defer {
                                unresolvedForkTotalWatermark = currentRawTotals
                            }
                            guard let last,
                                  let watermark = unresolvedForkTotalWatermark
                            else {
                                return
                            }

                            let rawLastDelta = tokenTotals(last)
                            let rawTotalDelta = Self.codexTotalDelta(from: watermark, to: currentRawTotals)
                            let adjustedDelta = Self.codexMinTotals(rawLastDelta, rawTotalDelta)
                            deltaInput = adjustedDelta.input
                            deltaCached = adjustedDelta.cached
                            deltaOutput = adjustedDelta.output
                            let prev = previousTotals ?? .init(input: 0, cached: 0, output: 0)
                            previousTotals = Self.codexAddTotals(prev, adjustedDelta)
                            rawTotalsBaseline = previousTotals
                        }

                        if !handledUnresolvedForkTotal,
                           let total,
                           forkedFromId != nil,
                           !hasUnresolvedForkBaseline
                        {
                            let rawTotals = tokenTotals(total)
                            let currentTotals: CostUsageCodexTotals = if let inheritedTotals {
                                CostUsageCodexTotals(
                                    input: max(0, rawTotals.input - inheritedTotals.input),
                                    cached: max(0, rawTotals.cached - inheritedTotals.cached),
                                    output: max(0, rawTotals.output - inheritedTotals.output))
                            } else {
                                rawTotals
                            }
                            let delta = sawDivergentTotals
                                ? Self.codexDivergentTotalDelta(
                                    rawBaseline: rawTotalsBaseline,
                                    countedBaseline: previousTotals,
                                    current: currentTotals)
                                : Self.codexTotalDelta(from: rawTotalsBaseline, to: currentTotals)
                            deltaInput = delta.input
                            deltaCached = delta.cached
                            deltaOutput = delta.output
                            let prev = previousTotals ?? .init(input: 0, cached: 0, output: 0)
                            previousTotals = Self.codexAddTotals(prev, delta)
                            rawTotalsBaseline = currentTotals
                            if !Self.codexTotalsEqual(rawTotalsBaseline, previousTotals) {
                                sawDivergentTotals = true
                            }
                            remainingInheritedTotals = nil
                        } else if !handledUnresolvedForkTotal, let last {
                            let rawDelta = CostUsageCodexTotals(
                                input: max(0, toInt(last["input_tokens"])),
                                cached: max(0, toInt(last["cached_input_tokens"] ?? last["cache_read_input_tokens"])),
                                output: max(0, toInt(last["output_tokens"])))
                            let hadRemainingInheritedTotals = remainingInheritedTotals != nil
                            var adjustedDelta = adjustedLastDelta(rawDelta)
                            deltaInput = adjustedDelta.input
                            deltaCached = adjustedDelta.cached
                            deltaOutput = adjustedDelta.output
                            let prev = previousTotals ?? .init(input: 0, cached: 0, output: 0)

                            if let total, !hasUnresolvedForkBaseline {
                                let rawTotals = tokenTotals(total)
                                let currentTotals: CostUsageCodexTotals = if let inheritedTotals {
                                    CostUsageCodexTotals(
                                        input: max(0, rawTotals.input - inheritedTotals.input),
                                        cached: max(0, rawTotals.cached - inheritedTotals.cached),
                                        output: max(0, rawTotals.output - inheritedTotals.output))
                                } else {
                                    rawTotals
                                }
                                let totalDelta = Self.codexTotalDelta(from: rawTotalsBaseline, to: currentTotals)
                                if !hadRemainingInheritedTotals,
                                   Self.codexShouldPreferTotalDelta(
                                       rawBaseline: rawTotalsBaseline,
                                       currentTotal: currentTotals,
                                       totalDelta: totalDelta,
                                       lastDelta: rawDelta,
                                       sawDivergentTotals: sawDivergentTotals)
                                {
                                    adjustedDelta = totalDelta
                                    deltaInput = adjustedDelta.input
                                    deltaCached = adjustedDelta.cached
                                    deltaOutput = adjustedDelta.output
                                    remainingInheritedTotals = nil
                                }
                                let countedTotals = Self.codexAddTotals(prev, adjustedDelta)
                                previousTotals = countedTotals
                                rawTotalsBaseline = currentTotals
                                if !Self.codexTotalsEqual(currentTotals, countedTotals) {
                                    sawDivergentTotals = true
                                }
                            } else {
                                let countedTotals = Self.codexAddTotals(prev, adjustedDelta)
                                previousTotals = countedTotals
                                rawTotalsBaseline = countedTotals
                            }
                        } else if !handledUnresolvedForkTotal, let total {
                            let rawTotals = tokenTotals(total)

                            let currentTotals: CostUsageCodexTotals = if let inheritedTotals {
                                CostUsageCodexTotals(
                                    input: max(0, rawTotals.input - inheritedTotals.input),
                                    cached: max(0, rawTotals.cached - inheritedTotals.cached),
                                    output: max(0, rawTotals.output - inheritedTotals.output))
                            } else {
                                rawTotals
                            }

                            let delta = sawDivergentTotals
                                ? Self.codexDivergentTotalDelta(
                                    rawBaseline: rawTotalsBaseline,
                                    countedBaseline: previousTotals,
                                    current: currentTotals)
                                : Self.codexTotalDelta(from: rawTotalsBaseline, to: currentTotals)
                            deltaInput = delta.input
                            deltaCached = delta.cached
                            deltaOutput = delta.output
                            let prev = previousTotals ?? .init(input: 0, cached: 0, output: 0)
                            previousTotals = Self.codexAddTotals(prev, delta)
                            rawTotalsBaseline = currentTotals
                            if !Self.codexTotalsEqual(rawTotalsBaseline, previousTotals) {
                                sawDivergentTotals = true
                            }
                            remainingInheritedTotals = nil
                        } else if !handledUnresolvedForkTotal {
                            return
                        }

                        if deltaInput == 0, deltaCached == 0, deltaOutput == 0 { return }
                        let cachedClamp = min(deltaCached, deltaInput)
                        let normModel = CostUsagePricing.normalizeCodexModel(model)
                        add(
                            dayKey: dayKey,
                            model: normModel,
                            input: deltaInput,
                            cached: cachedClamp,
                            output: deltaOutput)
                        if CostUsageDayRange.isInRange(
                            dayKey: dayKey,
                            since: range.scanSinceKey,
                            until: range.scanUntilKey)
                        {
                            rows.append(CodexUsageRow(
                                day: dayKey,
                                model: normModel,
                                turnID: Self.codexTurnID(from: payload) ?? currentTurnID,
                                input: deltaInput,
                                cached: cachedClamp,
                                output: deltaOutput))
                        }
                    }
                })
            if let deferredError {
                throw deferredError
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as CostUsageLogFile.ReadError {
            // A compressed log that cannot be fully decompressed is not a partial result to keep.
            throw error
        } catch {
            self.log.warning(
                "Codex cost usage failed while scanning session file",
                metadata: ["path": fileURL.path, "error": error.localizedDescription])
            parsedBytes = startOffset
            readToEnd = false
        }

        let scanWindow: FileScanWindow? = if readToEnd {
            FileScanWindow(
                since: hasEarlierUsage ? range.scanSinceKey : nil,
                until: hasLaterUsage ? range.scanUntilKey : nil)
        } else {
            nil
        }
        return CodexParseResult(
            days: days,
            parsedBytes: parsedBytes,
            lastModel: currentModel,
            lastTotals: sawDivergentTotals && !Self.codexTotalsEqual(rawTotalsBaseline, previousTotals)
                ? nil
                : previousTotals,
            lastCountedTotals: previousTotals,
            lastRawTotalsBaseline: rawTotalsBaseline,
            hasDivergentTotals: sawDivergentTotals && !Self.codexTotalsEqual(rawTotalsBaseline, previousTotals),
            lastCodexTurnID: currentTurnID,
            sessionId: sessionId,
            forkedFromId: forkedFromId,
            rows: rows,
            rolloutTimestamp: rolloutTimestamp,
            scanWindow: scanWindow)
    }

    private static func codexTurnID(from payload: [String: Any]) -> String? {
        if let turnID = payload["turn_id"] as? String ?? payload["turnId"] as? String ?? payload["id"] as? String {
            return turnID
        }
        if let info = payload["info"] as? [String: Any] {
            return info["turn_id"] as? String ?? info["turnId"] as? String ?? info["id"] as? String
        }
        return nil
    }

    private static func scanCodexFile(
        fileURL: URL,
        context: CodexFileScanContext,
        cache: inout CostUsageCache,
        state: inout CodexScanState) throws -> Bool
    {
        try context.checkCancellation?()
        let metadata = Self.codexFileMetadata(fileURL: fileURL)
        if let fileId = metadata.fileId, state.seenFileIds.contains(fileId) {
            Self.dropCachedCodexFile(path: metadata.path, cached: cache.files[metadata.path], cache: &cache)
            return false
        }

        let cached = cache.files[metadata.path]
        if let cached, let cachedSessionId = cached.sessionId,
           cached.size == metadata.size, cached.mtimeUnixMs == metadata.mtimeUnixMs,
           cached.fileIdentity == nil || cached.fileIdentity == metadata.fileId,
           state.seenSessionIds.contains(.init(sessionId: cachedSessionId, timestamp: cached.codexRolloutTimestamp))
        {
            context.resources.fileIndex.rememberMetadata(
                metadata, sessionId: cachedSessionId, timestamp: cached.codexRolloutTimestamp)
            Self.dropCachedCodexFile(path: metadata.path, cached: cached, cache: &cache)
            return false
        }
        if cached == nil, let rollout = context.resources.fileIndex.cachedRolloutIdentity(for: metadata),
           state.seenSessionIds.contains(rollout)
        {
            return false
        }

        let input = CodexFileScanInput(fileURL: fileURL, metadata: metadata, cached: cached)
        if Self.keepCachedCodexFileIfFresh(input: input, context: context, cache: &cache, state: &state) {
            return false
        }
        if try Self.appendCodexFileIncrementIfPossible(input: input, context: context, cache: &cache, state: &state) {
            return true
        }
        do {
            try Self.rescanCodexFile(input: input, context: context, cache: &cache, state: &state)
        } catch let error as CostUsageLogFile.ReadError {
            // Rescanning already removed this file's old days from the totals. Drop its entry too, and
            // claim neither its session nor its file, so a healthy copy counts and the next scan retries.
            cache.files.removeValue(forKey: metadata.path)
            self.log.warning(
                "Codex cost usage could not read a compressed session file",
                metadata: ["path": metadata.path, "error": error.localizedDescription])
        }
        return true
    }

    private static func makeCodexRefreshPlan(
        cache: CostUsageCache,
        range: CostUsageDayRange,
        now: Date,
        nowMs: Int64,
        options: Options,
        resuming: Bool,
        recoveringOverlay: Bool) -> CodexRefreshPlan
    {
        let refreshMs = Int64(max(0, options.refreshMinIntervalSeconds) * 1000)
        let roots = self.codexSessionsRoots(options: options)
        let rootsFingerprint = Self.codexRootsFingerprint(roots)
        let rootsChanged = cache.roots != rootsFingerprint
        let windowExpanded = Self.requestedWindowExpandsCache(range: range, cache: cache)
        let needsCostCacheMigration = cache.files.values.contains { Self.needsCodexCostCache($0, range: range) }
        let modelsDevLoad = ModelsDevCache.load(now: now, cacheRoot: options.cacheRoot)
        // Use one catalog snapshot throughout the scan, including a scan started without a catalog.
        let modelsDevCatalog = modelsDevLoad.artifact?.catalog ?? ModelsDevCatalog(providers: [:])
        let changedPriceModels = Set((cache.codexCatalogPriceKeys ?? [:]).compactMap { model, oldKey in
            Self.codexCatalogPriceKey(model, catalog: modelsDevCatalog) != oldKey ? model : nil
        })
        let priorityDatabases = Self.codexPriorityDatabases(options: options)
        let metadataKeys = priorityDatabases.map { Self.codexPriorityMetadataKey(databaseURL: $0) }
        let hasPriorityMetadata = metadataKeys.contains { $0.hasPrefix("sqlite:") }
        let codexPriorityMetadataKey = (metadataKeys.filter { $0.hasPrefix("sqlite:") }
            + metadataKeys.filter { !$0.hasPrefix("sqlite:") }).joined(separator: "|")
        let priorityMetadataChanged = Self.codexPriorityMetadataChanged(
            old: cache.codexPriorityMetadataKey,
            new: codexPriorityMetadataKey)
        let needsTurnIDCacheMigration = hasPriorityMetadata && cache.files.values.contains {
            $0.codexTurnIDs == nil && $0.touchesCodexScanWindow(
                sinceKey: range.scanSinceKey,
                untilKey: range.scanUntilKey)
        }
        let shouldInspectPriorityTurns = options.forceRescan || resuming || recoveringOverlay
            || windowExpanded
            || rootsChanged
            || needsCostCacheMigration
            || needsTurnIDCacheMigration
            || !changedPriceModels.isEmpty
            || priorityMetadataChanged
            || refreshMs == 0
            || cache.lastScanUnixMs == 0
            || nowMs - cache.lastScanUnixMs > refreshMs
        let priorityTurns: [String: CodexPriorityTurnMetadata] = shouldInspectPriorityTurns
            ? priorityDatabases.reduce(into: [:]) { turns, database in
                turns.merge(Self.codexPriorityTurns(
                    databaseURL: database, sinceDayKey: range.scanSinceKey, untilDayKey: range.scanUntilKey)) {
                    existing, _ in existing
                }
            } : [:]
        let priorityTurnKeys = Self.codexPriorityTurnKeys(priorityTurns)
        let priorityTurnIDsByDay = Self.codexPriorityTurnIDsByDay(priorityTurns)
        let priorityTurnsChanged = shouldInspectPriorityTurns
            && hasPriorityMetadata
            && Self.codexPriorityTurnKeysChanged(
                old: cache.codexPriorityTurnKeys,
                new: priorityTurnKeys,
                range: range)
        let changedPriorityTurnIDs = shouldInspectPriorityTurns && hasPriorityMetadata
            ? Self.changedPriorityTurnIDs(
                old: cache.codexPriorityTurnIDsByDay,
                new: priorityTurnIDsByDay,
                oldKeys: cache.codexPriorityTurnKeys,
                newKeys: priorityTurnKeys,
                range: range)
            : []
        let shouldRefresh = options.forceRescan
            || recoveringOverlay
            || windowExpanded
            || rootsChanged
            || needsCostCacheMigration
            || needsTurnIDCacheMigration
            || !changedPriceModels.isEmpty
            || priorityMetadataChanged
            || priorityTurnsChanged
            || refreshMs == 0
            || cache.lastScanUnixMs == 0
            || nowMs - cache.lastScanUnixMs > refreshMs

        return CodexRefreshPlan(
            refreshMs: refreshMs,
            roots: roots,
            rootsFingerprint: rootsFingerprint,
            rootsChanged: rootsChanged,
            windowExpanded: windowExpanded,
            needsCostCacheMigration: needsCostCacheMigration,
            modelsDevCatalog: modelsDevCatalog,
            codexPriorityMetadataKey: codexPriorityMetadataKey,
            hasPriorityMetadata: hasPriorityMetadata,
            priorityTurns: priorityTurns,
            priorityTurnKeys: priorityTurnKeys,
            priorityTurnIDsByDay: priorityTurnIDsByDay,
            changedPriceModels: changedPriceModels,
            priorityMetadataChanged: priorityMetadataChanged,
            priorityTurnsChanged: priorityTurnsChanged,
            needsTurnIDCacheMigration: needsTurnIDCacheMigration,
            changedPriorityTurnIDs: changedPriorityTurnIDs,
            shouldRefresh: shouldRefresh)
    }

    // swiftlint:disable:next function_body_length
    private static func loadCodexDaily(
        range: CostUsageDayRange,
        now: Date,
        options: Options,
        checkCancellation: CancellationCheck?) throws -> CostUsageDailyReport
    {
        var (cache, resuming, revision, overlayState) = CostUsageCacheIO.loadForScan(
            provider: .codex, cacheRoot: options.cacheRoot, forceRescan: options.forceRescan)
        let canWriteChanges = !options.forceRescan && !resuming && cache.lastScanUnixMs != 0
        var changedPaths: Set<String> = []
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let plan = Self.makeCodexRefreshPlan(
            cache: cache, range: range, now: now, nowMs: nowMs, options: options, resuming: resuming,
            recoveringOverlay: overlayState != .available)

        if plan.shouldRefresh || resuming {
            try checkCancellation?()
            let previousCheckpoint = cache.codexCheckpoint
            let canReusePriorityWork = previousCheckpoint?.since == range.scanSinceKey
                && previousCheckpoint?.until == range.scanUntilKey
                && previousCheckpoint?.prioritySource == plan.codexPriorityMetadataKey
                && previousCheckpoint?.priorityTurns == plan.priorityTurnKeys
            var checkpoint = CodexCheckpoint(
                since: range.scanSinceKey, until: range.scanUntilKey,
                prioritySource: plan.codexPriorityMetadataKey, priorityTurns: plan.priorityTurnKeys,
                visited: canReusePriorityWork ? previousCheckpoint?.visited ?? [] : [],
                lostDaysOutsideScanWindow: previousCheckpoint?.lostDaysOutsideScanWindow ?? false)
            cache.codexCheckpoint = nil
            if plan.priorityMetadataChanged {
                for path in cache.files.keys where !checkpoint.visited.contains(path) {
                    if cache.files[path]?.codexScanWindow != nil {
                        cache.files[path]?.codexScanWindow = nil
                        changedPaths.insert(path)
                    }
                }
            }
            if !plan.changedPriceModels.isEmpty {
                for path in cache.files.keys {
                    try checkCancellation?()
                    guard var usage = cache.files[path], let batches = usage.codexPricingBatches,
                          batches.contains(where: { !$0.models.isDisjoint(with: plan.changedPriceModels) })
                    else { continue }
                    Self.repriceCodexFile(&usage, batches: batches, catalog: plan.modelsDevCatalog)
                    cache.files[path] = usage
                    changedPaths.insert(path)
                }
            }

            let cachedSinceKey = cache.scanSinceKey
            let cachedUntilKey = cache.scanUntilKey
            let shouldRunColdCacheLookback = cache.files.isEmpty || plan.rootsChanged
            let coldCacheLookbackStart = Self.parseDayKey(range.scanSinceKey)
                .map { Calendar.current.startOfDay(for: $0) }
            var seenPaths: Set<String> = []
            var files: [URL] = []
            for root in plan.roots {
                try checkCancellation?()
                let rootFiles = try Self.listCodexSessionFiles(
                    root: root,
                    scanSinceKey: range.scanSinceKey,
                    scanUntilKey: range.scanUntilKey,
                    includeRecursive: options.forceRescan,
                    checkCancellation: checkCancellation)
                for fileURL in rootFiles.sorted(by: { $0.path < $1.path }) where !seenPaths.contains(fileURL.path) {
                    try checkCancellation?()
                    seenPaths.insert(fileURL.path)
                    files.append(fileURL)
                }

                if shouldRunColdCacheLookback, let coldCacheLookbackStart {
                    let recentlyModifiedFiles = try Self.listCodexRecentlyModifiedFiles(
                        root: root,
                        scanSinceKey: range.scanSinceKey,
                        scanUntilKey: range.scanUntilKey,
                        modifiedSince: coldCacheLookbackStart,
                        checkCancellation: checkCancellation)
                    for fileURL in recentlyModifiedFiles.sorted(by: { $0.path < $1.path })
                        where !seenPaths.contains(fileURL.path)
                    {
                        try checkCancellation?()
                        seenPaths.insert(fileURL.path)
                        files.append(fileURL)
                    }
                }
            }

            for fileURL in Self.cachedCodexSessionFiles(
                cache: cache,
                range: range,
                roots: plan.roots,
                excludingPaths: seenPaths)
                .sorted(by: { $0.path < $1.path })
            {
                try checkCancellation?()
                seenPaths.insert(fileURL.path)
                files.append(fileURL)
            }

            let filePathsInScan = Set(files.map(\.path))
            var scanState = CodexScanState(lostDaysOutsideScanWindow: checkpoint.lostDaysOutsideScanWindow)
            var progress = CostUsageCheckpointProgress()
            let fileIndex = CodexSessionFileIndex(
                files: files,
                roots: plan.roots,
                cachedFiles: cache.files,
                cachedSessionFiles: Self.cachedCodexSessionIndex(
                    cache: cache,
                    roots: plan.roots,
                    knownExistingPaths: filePathsInScan),
                savedMetadata: plan.rootsChanged && !resuming ? [:] : cache.codexSessionIndex ?? [:],
                checkCancellation: checkCancellation)
            let inheritedResolver = CodexInheritedTotalsResolver(
                fileIndex: fileIndex,
                checkCancellation: checkCancellation)
            let resources = CodexScanResources(
                fileIndex: fileIndex,
                inheritedResolver: inheritedResolver,
                modelsDevCatalog: plan.modelsDevCatalog,
                modelsDevCacheRoot: options.cacheRoot,
                priorityTurns: plan.priorityTurns)
            for fileURL in files {
                try checkCancellation?()
                let path = fileURL.path
                let reusePriorityWork = checkpoint.visited.contains(path)
                let expandsFileWindow = (plan.windowExpanded || resuming) &&
                    cache.files[fileURL.path]?.codexScanWindow?.covers(range) != true
                let cached = cache.files[path]
                let needsPricingInputs = cached != nil && cached?.codexPricingBatches == nil
                if needsPricingInputs, cached?.days.keys.contains(where: {
                    $0 < range.scanSinceKey || $0 > range.scanUntilKey
                }) == true {
                    // Cached totals from older builds cannot be repriced outside the days we read here.
                    scanState.lostDaysOutsideScanWindow = true
                }
                let context = CodexFileScanContext(
                    range: range,
                    forceFullScan: options.forceRescan || expandsFileWindow || needsPricingInputs
                        || (plan.priorityMetadataChanged && !reusePriorityWork),
                    dropDeferredCodexRows: options.forceRescan || needsPricingInputs
                        || plan.priorityMetadataChanged || plan.needsTurnIDCacheMigration,
                    requiresTurnIDCache: plan.needsTurnIDCacheMigration && !reusePriorityWork,
                    changedPriorityTurnIDs: reusePriorityWork ? [] : plan.changedPriorityTurnIDs,
                    resources: resources,
                    checkCancellation: checkCancellation)
                let readFile = try autoreleasepool {
                    try Self.scanCodexFile(fileURL: fileURL, context: context, cache: &cache, state: &scanState)
                }
                if readFile || (cached != nil && cache.files[path] == nil) {
                    changedPaths.insert(path)
                }
                if readFile, plan.priorityMetadataChanged || !plan.changedPriorityTurnIDs.isEmpty
                    || plan.needsTurnIDCacheMigration
                {
                    checkpoint.visited.insert(path)
                }
                if !options.forceRescan, progress.shouldSave(readFile: readFile) {
                    checkpoint.lostDaysOutsideScanWindow = scanState.lostDaysOutsideScanWindow
                    cache.codexCheckpoint = checkpoint
                    cache.codexSessionIndex = fileIndex.savedMetadata
                    cache.codexCatalogPriceKeys = Self.codexCatalogPriceKeys(cache: cache, catalog: plan.modelsDevCatalog)
                    CostUsageCacheIO.save(
                        provider: .codex, cache: cache, cacheRoot: options.cacheRoot, checkpoint: true)
                    cache.codexCheckpoint = nil
                }
            }
            try checkCancellation?()
            changedPaths.formUnion(scanState.changedPaths)

            Self.pruneForceRescanFilesOutsideWindow(
                cache: &cache,
                range: range,
                isForceRescan: options.forceRescan)

            let shouldDropAllUnscannedFiles = options.forceRescan || plan.rootsChanged || cache.files.isEmpty
            for key in cache.files.keys where !filePathsInScan.contains(key) {
                guard let old = cache.files[key] else { continue }
                let shouldDrop = shouldDropAllUnscannedFiles ||
                    old.touchesCodexScanWindow(sinceKey: range.scanSinceKey, untilKey: range.scanUntilKey)
                guard shouldDrop else { continue }
                Self.applyFileDays(cache: &cache, fileDays: old.days, sign: -1)
                cache.files.removeValue(forKey: key)
                changedPaths.insert(key)
            }

            if !shouldDropAllUnscannedFiles {
                for key in cache.files.keys {
                    guard let old = cache.files[key] else { continue }
                    guard old.touchesCodexScanWindow(sinceKey: range.scanSinceKey, untilKey: range.scanUntilKey)
                    else { continue }
                    guard FileManager.default.fileExists(atPath: key) else {
                        Self.applyFileDays(cache: &cache, fileDays: old.days, sign: -1)
                        cache.files.removeValue(forKey: key)
                        changedPaths.insert(key)
                        continue
                    }
                }
            }

            let shouldRetainWiderWindow = !options.forceRescan && !plan.priorityMetadataChanged
                && !plan.needsTurnIDCacheMigration && !scanState.lostDaysOutsideScanWindow
            let retainedSinceKey = shouldRetainWiderWindow
                ? [cachedSinceKey, range.scanSinceKey].compactMap(\.self).min() ?? range.scanSinceKey
                : range.scanSinceKey
            let retainedUntilKey = shouldRetainWiderWindow
                ? [cachedUntilKey, range.scanUntilKey].compactMap(\.self).max() ?? range.scanUntilKey
                : range.scanUntilKey
            if plan.windowExpanded {
                // A narrow scan can prune aggregate days while leaving valid per-file totals.
                cache.days.removeAll(keepingCapacity: true)
                for usage in cache.files.values {
                    Self.applyFileDays(cache: &cache, fileDays: usage.days, sign: 1)
                }
            }
            Self.pruneDays(cache: &cache, sinceKey: retainedSinceKey, untilKey: retainedUntilKey)
            cache.roots = plan.rootsFingerprint
            cache.scanSinceKey = retainedSinceKey
            cache.scanUntilKey = retainedUntilKey
            cache.codexCatalogPriceKeys = Self.codexCatalogPriceKeys(cache: cache, catalog: plan.modelsDevCatalog)
            cache.codexPriorityMetadataKey = plan.codexPriorityMetadataKey
            cache.codexSessionIndex = fileIndex.savedMetadata.isEmpty ? nil : fileIndex.savedMetadata.filter {
                FileManager.default.fileExists(atPath: $0.key)
            }
            if plan.hasPriorityMetadata {
                cache.codexPriorityTurnKeys = Self.mergePriorityTurnKeys(
                    existing: shouldRetainWiderWindow ? cache.codexPriorityTurnKeys : nil,
                    new: plan.priorityTurnKeys,
                    range: range,
                    retainedSinceKey: retainedSinceKey,
                    retainedUntilKey: retainedUntilKey)
                cache.codexPriorityTurnIDsByDay = Self.mergePriorityTurnIDsByDay(
                    existing: shouldRetainWiderWindow ? cache.codexPriorityTurnIDsByDay : nil,
                    new: plan.priorityTurnIDsByDay,
                    range: range,
                    retainedSinceKey: retainedSinceKey,
                    retainedUntilKey: retainedUntilKey)
            }
            cache.lastScanUnixMs = nowMs
            try checkCancellation?()
            CostUsageCacheIO.finishScan(
                provider: .codex, cache: cache, cacheRoot: options.cacheRoot, changedPaths: changedPaths,
                previous: canWriteChanges ? revision : nil, overlayState: overlayState)
        }

        CostUsageScanStatus.record(
            .codex, roots: plan.roots, files: cache.files,
            at: Date(timeIntervalSince1970: Double(cache.lastScanUnixMs) / 1000))
        return Self.buildCodexReportFromCache(
            cache: cache,
            range: range,
            modelsDevCatalog: plan.modelsDevCatalog,
            modelsDevCacheRoot: options.cacheRoot,
            priorityTurns: plan.priorityTurns)
    }
}

// swiftlint:enable type_body_length
