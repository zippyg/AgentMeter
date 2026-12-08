import CryptoKit
import Foundation

extension CostUsageScanner {
    // MARK: - Claude

    private struct ClaudeTokens {
        let input: Int
        let cacheRead: Int
        let cacheCreate: Int
        let cacheCreate1h: Int
        let output: Int
        let costNanos: Int
        let costPriced: Bool
    }

    private struct ClaudeDayModelKey: Hashable {
        let day: String
        let model: String
    }

    private struct ClaudeRepricedCost {
        var total: Double = 0
        var sampleCount: Int = 0
        var unresolved = false
    }

    static func defaultClaudeProjectsRoots(
        options: Options,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment) -> [URL]
    {
        if let override = options.claudeProjectsRoots { return override }

        var roots: [URL] = []

        if let env = environment["CLAUDE_CONFIG_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !env.isEmpty
        {
            for part in env.split(separator: ",") {
                let raw = String(part).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.isEmpty else { continue }
                let url = URL(fileURLWithPath: raw)
                if url.lastPathComponent == "projects" {
                    roots.append(url)
                } else {
                    roots.append(url.appendingPathComponent("projects", isDirectory: true))
                }
            }
        } else {
            roots.append(home.appendingPathComponent(".config/claude/projects", isDirectory: true))
            roots.append(home.appendingPathComponent(".claude/projects", isDirectory: true))
        }

        let seats = home.appendingPathComponent(".claude-swap-backup/sessions", isDirectory: true)
        let directories = (try? FileManager.default.contentsOfDirectory(
            at: seats, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        for seat in directories.sorted(by: { $0.path < $1.path }) {
            let projects = seat.appendingPathComponent("projects", isDirectory: true)
            if (try? projects.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                roots.append(projects)
            }
        }
        return roots
    }

    /// "slot:<n>" for a transcript under ~/.claude-swap-backup/sessions/<n>-<name>/projects.
    static func claudeSwapSlotAccount(fileURL: URL) -> String? {
        let parts = fileURL.pathComponents
        guard let index = parts.firstIndex(of: "sessions"), index > 0,
              parts[index - 1] == ".claude-swap-backup", index + 1 < parts.count,
              let slot = parts[index + 1].split(separator: "-").first.flatMap({ Int($0) }), slot > 0
        else { return nil }
        return "slot:\(slot)"
    }

    /// The account id from a session-owner or bridge-session line. Only the id is kept.
    static func claudeAccountMarker(_ bytes: Data) -> String? {
        guard let obj = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else { return nil }
        let raw = obj["accountUuid"] as? String ?? obj["ownerAccountUuid"] as? String
        guard let raw, raw.count <= 64,
              raw.range(of: "^[0-9A-Fa-f-]{8,64}$", options: .regularExpression) != nil else { return nil }
        // A one-way fingerprint, so the per-user export carries no account id. Each user maps it
        // back to a claude-swap slot from their own account list.
        return Self.claudeAccountKey(uuid: raw)
    }

    static func claudeSwapTimelineFiles(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        let url = home.appendingPathComponent(".claude-swap-backup/claude-swap.log")
        // Python's RotatingFileHandler uses .1 for the newest backup.
        return (0...9).reversed().map { $0 == 0 ? url : url.appendingPathExtension(String($0)) }
    }

    /// claude-swap's activation history (when, slot now active), oldest first.
    /// Used only for rows whose transcript names no account.
    static func claudeSwapTimeline(
        home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [(at: Int64, slot: Int)]
    {
        let formatter = self.claudeSwapLogDateFormatter(timeZone: .current)
        var timeline: [(at: Int64, slot: Int)] = []
        for file in self.claudeSwapTimelineFiles(home: home) {
            guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size <= 64 * 1024 * 1024 else { continue }
            _ = try? CostUsageJsonl.scan(fileURL: file, maxLineBytes: 16 * 1024, prefixBytes: 16 * 1024) { line in
                guard let text = String(data: line.bytes, encoding: .utf8),
                      let entry = self.claudeSwapTimelineEntry(text[...], formatter: formatter) else { return }
                timeline.append(entry)
            }
        }
        return timeline.sorted { $0.at < $1.at }
    }

    static func parseClaudeSwapTimeline(_ text: String, timeZone: TimeZone = .current) -> [(at: Int64, slot: Int)] {
        let formatter = self.claudeSwapLogDateFormatter(timeZone: timeZone)
        return text.split(separator: "\n").compactMap {
            self.claudeSwapTimelineEntry($0, formatter: formatter)
        }.sorted { $0.at < $1.at }
    }

    private static func claudeSwapLogDateFormatter(timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }

    private static func claudeSwapTimelineEntry(
        _ line: Substring, formatter: DateFormatter) -> (at: Int64, slot: Int)?
    {
        guard let delimiter = line.range(of: " - INFO - ") else { return nil }
        let message = line[delimiter.upperBound...]
        let slot: Int?
        if message.hasPrefix("Switched from account ") {
            let parts = message.dropFirst("Switched from account ".count).split(separator: " ", maxSplits: 3)
            guard parts.count >= 3, parts[1] == "to", Int(parts[0]) != nil else { return nil }
            slot = Int(parts[2])
        } else if message.hasPrefix("Added account "), let colon = message.firstIndex(of: ":") {
            // Saving the current login activates it. Adding an imported credential logs a source before the colon.
            slot = Int(message[message.index(message.startIndex, offsetBy: "Added account ".count)..<colon])
        } else {
            return nil
        }
        guard let slot, slot > 0, let date = formatter.date(from: String(line.prefix(19))) else { return nil }
        return (Int64(date.timeIntervalSince1970 * 1000), slot)
    }

    /// The slot active at a moment, or nil when the timeline is empty.
    static func claudeSwapSlot(at unixMs: Int64, timeline: [(at: Int64, slot: Int)]) -> String? {
        guard !timeline.isEmpty else { return nil }
        var low = 0, high = timeline.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if timeline[mid].at <= unixMs { low = mid } else { high = mid - 1 }
        }
        return timeline[low].at <= unixMs ? "slot:\(timeline[low].slot)" : nil
    }

    public static func claudeAccountKey(uuid: String) -> String {
        let digest = SHA256.hash(data: Data(uuid.lowercased().utf8))
        return "acct:" + digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    static func parseClaudeFile(
        fileURL: URL,
        range: CostUsageDayRange,
        providerFilter: ClaudeLogProviderFilter,
        startOffset: Int64 = 0,
        modelsDevCatalog: ModelsDevCatalog? = nil,
        modelsDevCacheRoot: URL? = nil) -> ClaudeParseResult
    {
        (
            try? self.parseClaudeFileCancellable(
                fileURL: fileURL,
                range: range,
                providerFilter: providerFilter,
                startOffset: startOffset,
                modelsDevCatalog: modelsDevCatalog,
                modelsDevCacheRoot: modelsDevCacheRoot,
                checkCancellation: nil))
            ?? ClaudeParseResult(
                days: [:], rows: .init([]), parsedBytes: startOffset, endOffset: nil, finalAccount: nil)
    }

    static func parseClaudeFileCancellable(
        fileURL: URL,
        range: CostUsageDayRange,
        providerFilter: ClaudeLogProviderFilter,
        startOffset: Int64 = 0,
        modelsDevCatalog: ModelsDevCatalog? = nil,
        modelsDevCacheRoot: URL? = nil,
        initialAccount: String? = nil,
        pricingResolver: CostUsagePricing.ClaudePricingResolver? = nil,
        includeDayTotals: Bool = true,
        checkCancellation: CancellationCheck? = nil) throws -> ClaudeParseResult
    {
        func add(dayKey: String, model: String, tokens: ClaudeTokens, days: inout [String: [String: [Int]]]) {
            guard CostUsageDayRange.isInRange(dayKey: dayKey, since: range.scanSinceKey, until: range.scanUntilKey)
            else { return }
            let normModel = CostUsagePricing.normalizeClaudeModel(model)
            var dayModels = days[dayKey] ?? [:]
            var packed = dayModels[normModel] ?? [0, 0, 0, 0, 0, 0, 0, 0]
            packed[0] = (packed[safe: 0] ?? 0) + tokens.input
            packed[1] = (packed[safe: 1] ?? 0) + tokens.cacheRead
            packed[2] = (packed[safe: 2] ?? 0) + tokens.cacheCreate
            packed[3] = (packed[safe: 3] ?? 0) + tokens.output
            packed[4] = (packed[safe: 4] ?? 0) + tokens.costNanos
            packed[5] = (packed[safe: 5] ?? 0) + 1
            packed[6] = (packed[safe: 6] ?? 0) + (tokens.costPriced ? 1 : 0)
            packed[7] = (packed[safe: 7] ?? 0) + tokens.cacheCreate1h
            dayModels[normModel] = packed
            days[dayKey] = dayModels
        }

        let decoder = JSONDecoder()
        let pricing = pricingResolver ?? .init(catalog: modelsDevCatalog, cacheRoot: modelsDevCacheRoot)
        let pathRole = Self.claudePathRole(fileURL: fileURL)
        // The account a row ran under: the latest account marker seen in this file, else the
        // claude-swap home the file lives in. Markers change mid-file when the login is switched.
        var currentAccount = initialAccount ?? Self.claudeSwapSlotAccount(fileURL: fileURL)
        var keyedRows: [ClaudeRowKey: ClaudeUsageRow] = [:]
        var unkeyedRows: [ClaudeUsageRow] = []

        let maxLineBytes = 512 * 1024
        // Keep the full line so usage at the tail isn't dropped on large tool outputs.
        let prefixBytes = maxLineBytes
        let costScale = 1_000_000_000.0

        var hasEarlierUsage = false
        var hasLaterUsage = false
        let position: CostUsageJsonl.ScanPosition?
        do {
            position = try CostUsageJsonl.scanToEnd(
                fileURL: fileURL,
                offset: startOffset,
                maxLineBytes: maxLineBytes,
                prefixBytes: prefixBytes,
                checkCancellation: checkCancellation,
                onLine: { line in
                    guard !line.bytes.isEmpty else { return }
                    guard !line.wasTruncated else { return }
                    guard line.bytes.containsAscii(#""type":"assistant""#) else {
                        if line.bytes.containsAscii(#"ccountUuid""#),
                           let account = Self.claudeAccountMarker(line.bytes)
                        {
                            currentAccount = account
                        }
                        return
                    }
                    guard line.bytes.containsAscii(#""usage""#) else { return }

                    autoreleasepool {
                        guard let line = Self.decodeClaudeTranscriptLine(
                            line.bytes, decoder: decoder, filter: providerFilter),
                            let message = line.message, let model = message.model, let usage = message.usage,
                            let rawTimestamp = line.timestamp, let timestamp = Self.dateFromTimestamp(rawTimestamp),
                            let dayKey = Self.dayKeyFromTimestamp(rawTimestamp) ?? Self.dayKeyFromParsedISO(rawTimestamp)
                        else { return }
                        let input = max(0, usage.input_tokens ?? 0)
                        let cacheCreate = max(0, usage.cache_creation_input_tokens ?? 0)
                        let cacheCreate1h = min(cacheCreate, max(0, usage.cache_creation?.ephemeral_1h_input_tokens ?? 0))
                        let cacheRead = max(0, usage.cache_read_input_tokens ?? 0)
                        let output = max(0, usage.output_tokens ?? 0)
                        if input == 0, cacheCreate == 0, cacheRead == 0, output == 0 { return }

                        if dayKey < range.scanSinceKey {
                            hasEarlierUsage = true
                            return
                        }
                        if dayKey > range.scanUntilKey {
                            hasLaterUsage = true
                            return
                        }

                        let cost = pricing.costUSD(
                            model: model, input: input, cacheRead: cacheRead, cacheCreation: cacheCreate,
                            cacheCreation1h: cacheCreate1h, output: output, date: timestamp)
                        let costNanos = cost.map { Int(($0 * costScale).rounded()) } ?? 0
                        let tokens = ClaudeTokens(
                            input: input,
                            cacheRead: cacheRead,
                            cacheCreate: cacheCreate,
                            cacheCreate1h: cacheCreate1h,
                            output: output,
                            costNanos: costNanos,
                            costPriced: cost != nil)

                        let normalizedModel = CostUsagePricing.normalizeClaudeModel(model)
                        let row = ClaudeUsageRow(
                            dayKey: dayKey,
                            model: normalizedModel,
                            sessionId: line.session,
                            messageId: message.id,
                            requestId: line.request,
                            timestampUnixMs: Int64((timestamp.timeIntervalSince1970 * 1000).rounded()),
                            isSidechain: line.isSidechain ?? false,
                            pathRole: pathRole,
                            input: tokens.input,
                            cacheRead: tokens.cacheRead,
                            cacheCreate: tokens.cacheCreate,
                            cacheCreate1h: tokens.cacheCreate1h,
                            output: tokens.output,
                            costNanos: tokens.costNanos,
                            costPriced: tokens.costPriced,
                            account: currentAccount)

                        // Keep the final cumulative streaming chunk for each identified message.
                        if let key = Self.claudeCanonicalRowKey(row) {
                            keyedRows[key] = row
                        } else {
                            // Older logs omit IDs; treat each line as distinct to avoid dropping usage.
                            unkeyedRows.append(row)
                        }
                    }
                })
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            position = nil
        }

        let rows = Self.packClaudeRows(keyedRows: keyedRows, unkeyedRows: unkeyedRows)
        var days: [String: [String: [Int]]] = [:]
        if includeDayTotals {
            for index in rows.indices {
                let row = rows.row(at: index, includeIdentifiers: false)
                let tokens = ClaudeTokens(
                    input: row.input,
                    cacheRead: row.cacheRead,
                    cacheCreate: row.cacheCreate,
                    cacheCreate1h: row.cacheCreate1h ?? 0,
                    output: row.output,
                    costNanos: row.costNanos,
                    costPriced: row.costPriced ?? (row.costNanos > 0))
                add(dayKey: row.dayKey, model: row.model, tokens: tokens, days: &days)
            }
        }

        return ClaudeParseResult(
            days: days, rows: rows, parsedBytes: position?.checkpoint ?? startOffset, endOffset: position?.endOffset,
            finalAccount: currentAccount,
            scanWindow: position.map { _ in
                FileScanWindow(
                    since: hasEarlierUsage ? range.scanSinceKey : nil,
                    until: hasLaterUsage ? range.scanUntilKey : nil)
            })
    }

    // The fallback remains the reference for older numeric shapes and arbitrary Vertex metadata.
    @TaskLocal static var useLegacyClaudeLineDecoder = false

    struct ClaudeTranscriptLine: Decodable {
        struct Metadata: Decodable {
            let sessionId: String?
        }

        struct Message: Decodable {
            struct Usage: Decodable {
                struct CacheCreation: Decodable {
                    let ephemeral_1h_input_tokens: Int?
                }

                let input_tokens: Int?
                let cache_read_input_tokens: Int?
                let cache_creation_input_tokens: Int?
                let output_tokens: Int?
                let cache_creation: CacheCreation?
            }

            let id: String?
            let model: String?
            let usage: Usage?
            let metadata: Metadata?
        }

        let type: String?
        let timestamp: String?
        let isSidechain: Bool?
        let requestId: String?
        let request_id: String?
        let sessionId: String?
        let session_id: String?
        let metadata: Metadata?
        let message: Message?

        var request: String? { self.requestId ?? self.request_id }
        var session: String? {
            self.sessionId ?? self.session_id ?? self.metadata?.sessionId ?? self.message?.metadata?.sessionId
        }
    }

    private static func decodeClaudeTranscriptLine(
        _ bytes: Data, decoder: JSONDecoder, filter: ClaudeLogProviderFilter) -> ClaudeTranscriptLine?
    {
        if !self.useLegacyClaudeLineDecoder,
           let line = try? decoder.decode(ClaudeTranscriptLine.self, from: bytes)
        {
            guard line.type == "assistant" else { return nil }
            guard filter != .all else { return line }
            if !Self.mayContainClaudeVertexMetadata(bytes) {
                guard let model = line.message?.model else { return nil }
                let isVertex = Self.hasClaudeVertexIdentifiers(
                    messageID: line.message?.id, requestID: line.request, model: model)
                return (filter == .vertexAIOnly) == isVertex ? line : nil
            }
        }

        guard let object = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
              object["type"] as? String == "assistant",
              Self.matchesClaudeProviderFilter(obj: object, filter: filter),
              let timestamp = object["timestamp"] as? String,
              let message = object["message"] as? [String: Any],
              let model = message["model"] as? String,
              let usage = message["usage"] as? [String: Any]
        else { return nil }

        func metadata(_ value: Any?) -> ClaudeTranscriptLine.Metadata? {
            guard let session = (value as? [String: Any])?["sessionId"] as? String else { return nil }
            return .init(sessionId: session)
        }

        let cacheCreation = (usage["cache_creation"] as? [String: Any])?["ephemeral_1h_input_tokens"] as? NSNumber
        return ClaudeTranscriptLine(
            type: "assistant",
            timestamp: timestamp,
            isSidechain: (object["isSidechain"] as? NSNumber)?.boolValue,
            requestId: object["requestId"] as? String,
            request_id: object["request_id"] as? String,
            sessionId: object["sessionId"] as? String,
            session_id: object["session_id"] as? String,
            metadata: metadata(object["metadata"]),
            message: .init(
                id: message["id"] as? String,
                model: model,
                usage: .init(
                    input_tokens: (usage["input_tokens"] as? NSNumber)?.intValue,
                    cache_read_input_tokens: (usage["cache_read_input_tokens"] as? NSNumber)?.intValue,
                    cache_creation_input_tokens: (usage["cache_creation_input_tokens"] as? NSNumber)?.intValue,
                    output_tokens: (usage["output_tokens"] as? NSNumber)?.intValue,
                    cache_creation: cacheCreation.map { .init(ephemeral_1h_input_tokens: $0.intValue) }),
                metadata: metadata(message["metadata"])))
    }

    static func mayContainClaudeVertexMetadata(_ bytes: Data) -> Bool {
        bytes.withUnsafeBytes { Self.mayContainClaudeVertexMetadata($0.bindMemory(to: UInt8.self)) }
    }

    // The byte loop also runs in debug builds when scanning the full local corpus.
    @_optimize(speed)
    private static func mayContainClaudeVertexMetadata(_ buffer: UnsafeBufferPointer<UInt8>) -> Bool {
        // Unknown nested metadata can use either case or spell a marker with a Unicode escape.
        guard let bytes = buffer.baseAddress else { return false }
        for index in 0..<max(0, buffer.count - 1) {
            switch bytes[index] | 0x20 {
            case 0x7C where bytes[index] == 0x5C && bytes[index + 1] | 0x20 == 0x75: return true // \u
            case 0x67 where index + 2 < buffer.count: // gcp
                if bytes[index + 1] | 0x20 == 0x63, bytes[index + 2] | 0x20 == 0x70 { return true }
            case 0x76 where index + 5 < buffer.count: // vertex
                if bytes[index + 1] | 0x20 == 0x65, bytes[index + 2] | 0x20 == 0x72,
                   bytes[index + 3] | 0x20 == 0x74, bytes[index + 4] | 0x20 == 0x65,
                   bytes[index + 5] | 0x20 == 0x78 { return true }
            default: continue
            }
        }
        return false
    }

    private static func claudePathRole(fileURL: URL) -> ClaudePathRole {
        fileURL.path.contains("/subagents/") ? .subagent : .parent
    }

    private enum ClaudeRowKey: Hashable, Comparable {
        case request(message: String, request: String)
        case session(session: String, message: String)

        static func < (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case let (.request(leftMessage, leftID), .request(rightMessage, rightID)):
                (leftMessage, leftID) < (rightMessage, rightID)
            case let (.session(leftID, leftMessage), .session(rightID, rightMessage)):
                (leftID, leftMessage) < (rightID, rightMessage)
            case (.request, .session): true
            case (.session, .request): false
            }
        }
    }

    private static func claudeCanonicalRowKey(_ row: ClaudeUsageRow) -> ClaudeRowKey? {
        guard let messageID = row.messageId else { return nil }
        // Copied fork history keeps request IDs even when the session ID changes.
        if let requestID = row.requestId { return .request(message: messageID, request: requestID) }
        if let sessionID = row.sessionId { return .session(session: sessionID, message: messageID) }
        return nil
    }

    private static func mergeClaudeRows(existing: ClaudeStoredRows, delta: ClaudeStoredRows) -> ClaudeStoredRows {
        guard !delta.isEmpty else { return existing }
        var keyedRows: [ClaudeRowKey: ClaudeUsageRow] = [:]
        var unkeyedRows: [ClaudeUsageRow] = []

        for row in existing {
            if let key = Self.claudeCanonicalRowKey(row) {
                keyedRows[key] = row
            } else {
                unkeyedRows.append(row)
            }
        }
        for row in delta {
            if let key = Self.claudeCanonicalRowKey(row) {
                keyedRows[key] = row
            } else {
                unkeyedRows.append(row)
            }
        }

        return Self.packClaudeRows(keyedRows: keyedRows, unkeyedRows: unkeyedRows)
    }

    private static func packClaudeRows(
        keyedRows: [ClaudeRowKey: ClaudeUsageRow], unkeyedRows: [ClaudeUsageRow]) -> ClaudeStoredRows
    {
        ClaudeStoredRows(
            keyedRows: keyedRows.keys.sorted().lazy.compactMap { keyedRows[$0] },
            unkeyedRows: unkeyedRows,
            count: keyedRows.count + unkeyedRows.count)
    }

    private static func claudeRowWins(
        lhs: (file: UInt32, row: ClaudeUsageRow),
        rhs: (file: UInt32, row: ClaudeUsageRow)) -> Bool
    {
        if lhs.row.isSidechain != rhs.row.isSidechain {
            return rhs.row.isSidechain
        }
        if lhs.row.pathRole != rhs.row.pathRole {
            return rhs.row.pathRole == .subagent
        }
        return lhs.file < rhs.file
    }

    private struct ClaudeRowLocation: Equatable {
        let file: UInt32
        let row: UInt32
    }

    enum ClaudeDigestKey: Hashable {
        typealias Digest = ClaudeStoredRows.IdentifierDigest
        case request(message: Digest, request: Digest)
        case session(session: String, message: Digest)
    }

    private struct ClaudeRequestAlias {
        let key: ClaudeRowKey
        let digestKey: ClaudeDigestKey
    }

    private struct ClaudeReconcileFile {
        let rows: ClaudeStoredRows
        let selected: [Int]?

        var count: Int { self.selected?.count ?? self.rows.count }

        func index(at position: Int) -> Int {
            self.selected?[position] ?? position
        }
    }

    static func forEachReconciledClaudeRow(
        cache: CostUsageCache,
        includeIdentifiers: Bool = true,
        hashRowKey: (ClaudeDigestKey) -> Int = { $0.hashValue },
        selectedRows: [String: [Int]]? = nil,
        visit: (ClaudeUsageRow) -> Void)
    {
        // Sorted file numbers preserve the original path tie-break.
        let files: [ClaudeReconcileFile] = (selectedRows?.keys.sorted() ?? cache.files.keys.sorted()).compactMap { path in
            guard let rows = cache.files[path]?.claudeRows else { return nil }
            return ClaudeReconcileFile(rows: rows, selected: selectedRows?[path])
        }
        let aliases = Self.claudeRequestAliases(files: files)

        func textKey(_ row: ClaudeUsageRow) -> ClaudeRowKey? {
            guard let key = Self.claudeCanonicalRowKey(row) else { return nil }
            return row.requestId == nil ? aliases[key]?.key ?? key : key
        }

        func digestKey(rows: ClaudeStoredRows, index: Int) -> ClaudeDigestKey? {
            guard let message = rows.messageDigest(at: index) else { return nil }
            if let request = rows.requestDigest(at: index) { return .request(message: message, request: request) }
            guard let session = rows.sessionID(at: index) else { return nil }
            if !aliases.isEmpty, let key = Self.claudeCanonicalRowKey(rows[index]), let alias = aliases[key] {
                return alias.digestKey
            }
            return .session(session: session, message: message)
        }

        func cachedRow(_ location: ClaudeRowLocation) -> ClaudeUsageRow {
            files[Int(location.file)].rows[Int(location.row)]
        }

        var winners: [Int: ClaudeRowLocation] = [:]
        var collisions: [ClaudeRowKey: ClaudeRowLocation] = [:]

        for (file, selection) in files.enumerated() {
            let rows = selection.rows
            for position in 0..<selection.count {
                let index = selection.index(at: position)
                guard let key = digestKey(rows: rows, index: index) else {
                    visit(rows.row(at: index, includeIdentifiers: includeIdentifiers))
                    continue
                }
                let hash = hashRowKey(key)
                let candidate = ClaudeRowLocation(file: UInt32(file), row: UInt32(index))
                guard let existing = winners[hash] else {
                    winners[hash] = candidate
                    continue
                }
                // A matching hash only finds a candidate. Confirm the original IDs, including
                // when the full 128-bit digests coincide.
                let row = rows[index]
                guard let exact = textKey(row) else { continue }
                let existingRow = cachedRow(existing)
                if textKey(existingRow) == exact {
                    if Self.claudeRowWins(lhs: (candidate.file, row), rhs: (existing.file, existingRow)) {
                        winners[hash] = candidate
                    }
                } else if let other = collisions[exact] {
                    if Self.claudeRowWins(lhs: (candidate.file, row), rhs: (other.file, cachedRow(other))) {
                        collisions[exact] = candidate
                    }
                } else {
                    collisions[exact] = candidate
                }
            }
        }

        for (file, selection) in files.enumerated() {
            let rows = selection.rows
            for position in 0..<selection.count {
                let index = selection.index(at: position)
                guard let key = digestKey(rows: rows, index: index) else { continue }
                let candidate = ClaudeRowLocation(file: UInt32(file), row: UInt32(index))
                if winners[hashRowKey(key)] == candidate
                    || (!collisions.isEmpty && textKey(rows[index]).flatMap { collisions[$0] } == candidate)
                {
                    visit(rows.row(at: index, includeIdentifiers: includeIdentifiers))
                }
            }
        }
    }

    private static func claudeRequestAliases(files: [ClaudeReconcileFile]) -> [ClaudeRowKey: ClaudeRequestAlias] {
        var unresolved: Set<ClaudeRowKey> = []
        var candidateDigests: Set<ClaudeDigestKey> = []
        for file in files {
            let rows = file.rows
            for position in 0..<file.count {
                let index = file.index(at: position)
                guard rows.requestDigest(at: index) == nil, let message = rows.messageDigest(at: index), let session = rows.sessionID(at: index),
                      let key = Self.claudeCanonicalRowKey(rows[index])
                else { continue }
                unresolved.insert(key)
                candidateDigests.insert(.session(session: session, message: message))
            }
        }
        guard !unresolved.isEmpty else { return [:] }

        var aliases: [ClaudeRowKey: ClaudeRequestAlias] = [:]
        for file in files {
            let rows = file.rows
            for position in 0..<file.count {
                let index = file.index(at: position)
                guard let request = rows.requestDigest(at: index), let message = rows.messageDigest(at: index),
                      let session = rows.sessionID(at: index),
                      candidateDigests.contains(.session(session: session, message: message))
                else { continue }
                let row = rows[index]
                guard let messageID = row.messageId, let requestID = row.requestId else { continue }
                let sessionKey = ClaudeRowKey.session(session: session, message: messageID)
                guard unresolved.contains(sessionKey) else { continue }
                let requestKey = ClaudeRowKey.request(message: messageID, request: requestID)
                if let oldRequest = aliases[sessionKey], oldRequest.key != requestKey {
                    // Ambiguous mappings keep the request-less row separate.
                    aliases.removeValue(forKey: sessionKey)
                    unresolved.remove(sessionKey)
                } else {
                    aliases[sessionKey] = ClaudeRequestAlias(
                        key: requestKey, digestKey: .request(message: message, request: request))
                }
            }
        }
        return aliases
    }

    private static func makeClaudeFileUsage(
        mtimeMs: Int64,
        size: Int64,
        rows: ClaudeStoredRows,
        parsedBytes: Int64?,
        checkpointFingerprint: UInt64?,
        finalAccount: String?,
        fileIdentity: String?) -> CostUsageFileUsage
    {
        var usage = makeFileUsage(
            mtimeUnixMs: mtimeMs,
            size: size,
            days: [:],
            parsedBytes: parsedBytes,
            claudeRows: rows)
        usage.finalClaudeAccount = finalAccount
        usage.checkpointFingerprint = checkpointFingerprint
        usage.fileIdentity = fileIdentity
        return usage
    }

    private static let vertexProviderKeys: Set<String> = [
        "provider",
        "platform",
        "backend",
        "api_provider",
        "apiprovider",
        "api_type",
        "apitype",
        "source",
        "vendor",
        "client",
    ]

    private static func matchesClaudeProviderFilter(
        obj: [String: Any],
        filter: ClaudeLogProviderFilter) -> Bool
    {
        switch filter {
        case .all:
            true
        case .vertexAIOnly:
            self.isVertexAIUsageEntry(obj: obj)
        case .excludeVertexAI:
            !self.isVertexAIUsageEntry(obj: obj)
        }
    }

    private static func isVertexAIUsageEntry(obj: [String: Any]) -> Bool {
        let message = obj["message"] as? [String: Any]
        if Self.hasClaudeVertexIdentifiers(
            messageID: message?["id"] as? String,
            requestID: obj["requestId"] as? String ?? obj["request_id"] as? String,
            model: message?["model"] as? String)
        {
            return true
        }

        // Fallback: check for explicit Vertex AI metadata fields
        var candidates: [[String: Any]] = [obj]
        if let metadata = obj["metadata"] as? [String: Any] { candidates.append(metadata) }
        if let request = obj["request"] as? [String: Any] { candidates.append(request) }
        if let context = obj["context"] as? [String: Any] { candidates.append(context) }
        if let client = obj["client"] as? [String: Any] { candidates.append(client) }
        if let message = obj["message"] as? [String: Any] {
            if let metadata = message["metadata"] as? [String: Any] { candidates.append(metadata) }
            if let request = message["request"] as? [String: Any] { candidates.append(request) }
        }

        return candidates.contains { Self.containsVertexAIMetadata(in: $0) }
    }

    private static func hasClaudeVertexIdentifiers(
        messageID: String?, requestID: String?, model: String?) -> Bool
    {
        messageID?.contains("_vrtx_") == true || requestID?.contains("_vrtx_") == true
            || (model?.hasPrefix("claude-") == true && model?.contains("@") == true)
    }

    private static func containsVertexAIMetadata(in dict: [String: Any]) -> Bool {
        for (key, value) in dict {
            let lowerKey = key.lowercased()
            if lowerKey.contains("vertex") || lowerKey.contains("gcp") {
                return true
            }
            if Self.vertexProviderKeys.contains(lowerKey),
               let text = value as? String,
               Self.stringLooksVertex(text)
            {
                return true
            }
            if let nested = value as? [String: Any] {
                if Self.containsVertexAIMetadata(in: nested) { return true }
            } else if let array = value as? [Any] {
                if Self.containsVertexAIMetadata(in: array) { return true }
            }
        }

        return false
    }

    private static func containsVertexAIMetadata(in array: [Any]) -> Bool {
        for entry in array {
            if let dict = entry as? [String: Any] {
                if self.containsVertexAIMetadata(in: dict) { return true }
            }
        }

        return false
    }

    private static func stringLooksVertex(_ value: String) -> Bool {
        value.lowercased().contains("vertex")
    }

    private static func claudeRootCandidates(for rootPath: String) -> [String] {
        if rootPath.hasPrefix("/var/") {
            return ["/private" + rootPath, rootPath]
        }
        if rootPath.hasPrefix("/private/var/") {
            let trimmed = String(rootPath.dropFirst("/private".count))
            return [rootPath, trimmed]
        }
        return [rootPath]
    }

    private struct ClaudeReportChanges {
        var days: Set<String> = []
        var messages: Set<ClaudeStoredRows.IdentifierDigest> = []

        mutating func record(_ rows: ClaudeStoredRows?) {
            guard let rows else { return }
            for index in rows.indices {
                self.days.insert(rows.dayKey(at: index))
                if let message = rows.messageDigest(at: index) {
                    self.messages.insert(message)
                }
            }
        }

        mutating func recordAppend(_ delta: ClaudeStoredRows, replacing existing: ClaudeStoredRows) {
            guard !delta.isEmpty else { return }
            let messages = Set(delta.indices.compactMap { delta.messageDigest(at: $0) })
            // A streaming replacement can change the day as well as the usage.
            for index in existing.indices {
                if let message = existing.messageDigest(at: index), messages.contains(message) {
                    self.days.insert(existing.dayKey(at: index))
                }
            }
            self.record(delta)
        }

        mutating func selectRows(in cache: CostUsageCache) -> [String: [Int]] {
            guard !self.days.isEmpty else { return [:] }
            // A new or removed copy can change the winner on a different day.
            for usage in cache.files.values {
                guard let rows = usage.claudeRows else { continue }
                for index in rows.indices {
                    if let message = rows.messageDigest(at: index), self.messages.contains(message) {
                        self.days.insert(rows.dayKey(at: index))
                    }
                }
            }
            // Include every cross-day competitor for a row on a changed day. A message digest
            // only finds candidates. Reconciliation still checks exact identifiers and aliases.
            let days = self.days
            var dayMessages: Set<ClaudeStoredRows.IdentifierDigest> = []
            for usage in cache.files.values {
                guard let rows = usage.claudeRows else { continue }
                for index in rows.indices where days.contains(rows.dayKey(at: index)) {
                    if let message = rows.messageDigest(at: index) { dayMessages.insert(message) }
                }
            }
            var selected: [String: [Int]] = [:]
            for (path, usage) in cache.files {
                guard let rows = usage.claudeRows else { continue }
                for index in rows.indices {
                    if days.contains(rows.dayKey(at: index))
                        || rows.messageDigest(at: index).map(dayMessages.contains) == true
                    {
                        selected[path, default: []].append(index)
                    }
                }
            }
            return selected
        }
    }

    private struct ClaudeReportMemo {
        let revision: CostUsageCacheIO.Revision
        let range: CostUsageDayRange
        let filter: ClaudeLogProviderFilter
        let supportingFiles: [CodexFileMetadata]
        let report: CostUsageDailyReport
    }

    private static let claudeReportLock = NSLock()
    private nonisolated(unsafe) static var claudeReportMemo: ClaudeReportMemo?

    private final class ClaudeScanState {
        var cache: CostUsageCache
        var touched: Set<String>
        var changedPaths: Set<String> = []
        var reportChanges: ClaudeReportChanges?
        var fileIdentities: Set<String> = []
        let range: CostUsageDayRange
        let providerFilter: ClaudeLogProviderFilter
        let windowExpanded: Bool
        let pricing: CostUsagePricing.ClaudePricingResolver
        let checkCancellation: CancellationCheck?

        init(
            cache: CostUsageCache,
            range: CostUsageDayRange,
            providerFilter: ClaudeLogProviderFilter,
            windowExpanded: Bool,
            pricing: CostUsagePricing.ClaudePricingResolver,
            checkCancellation: CancellationCheck?)
        {
            self.cache = cache
            self.touched = []
            self.range = range
            self.providerFilter = providerFilter
            self.windowExpanded = windowExpanded
            self.pricing = pricing
            self.checkCancellation = checkCancellation
        }
    }

    private static func processClaudeFile(
        metadata: CodexFileMetadata,
        state: ClaudeScanState) throws -> Bool
    {
        let path = metadata.path
        let identity = metadata.fileId
        let size = metadata.size
        let mtimeMs = metadata.mtimeUnixMs
        if let identity, !state.fileIdentities.insert(identity).inserted
        {
            return false
        }
        state.touched.insert(path)
        let cached = state.cache.files[path]
        let needsWiderRead = state.windowExpanded && cached?.claudeScanWindow?.covers(state.range) != true

        if let cached,
           cached.mtimeUnixMs == mtimeMs,
           cached.size == size,
           cached.fileIdentity == nil || cached.fileIdentity == identity,
           !needsWiderRead
        {
            if cached.fileIdentity == nil, identity != nil {
                state.cache.files[path]?.fileIdentity = identity
                state.changedPaths.insert(path)
            }
            return false
        }

        state.changedPaths.insert(path)
        let url = URL(fileURLWithPath: path)
        if let cached, let rows = cached.claudeRows, !needsWiderRead {
            let startOffset = cached.parsedBytes ?? cached.size
            let canIncremental = identity != nil && cached.fileIdentity == identity
                // A final record without a newline may already contribute. Replace this file
                // on growth so even records without message IDs cannot be counted twice.
                && size > cached.size && startOffset > 0 && startOffset == cached.size
                && cached.checkpointFingerprint.map {
                    $0 == CostUsageJsonl.checkpointFingerprint(fileURL: url, offset: startOffset)
                } == true
            if canIncremental {
                let delta = try try Self.parseClaudeFileCancellable(
                    fileURL: url,
                    range: state.range,
                    providerFilter: state.providerFilter,
                    startOffset: startOffset,
                    initialAccount: cached.finalClaudeAccount,
                    pricingResolver: state.pricing,
                    includeDayTotals: false,
                    checkCancellation: state.checkCancellation)
                state.reportChanges?.recordAppend(delta.rows, replacing: rows)
                let mergedRows = Self.mergeClaudeRows(existing: rows, delta: delta.rows)
                // A failed read can have emitted keyless rows. Mark its size unknown so
                // the next scan replaces the whole file instead of replaying the same rows.
                state.cache.files[path] = Self.makeClaudeFileUsage(
                    mtimeMs: mtimeMs,
                    size: delta.endOffset ?? 0,
                    rows: mergedRows,
                    parsedBytes: delta.parsedBytes,
                    checkpointFingerprint: CostUsageJsonl.checkpointFingerprint(fileURL: url, offset: delta.parsedBytes),
                    finalAccount: delta.finalAccount,
                    fileIdentity: identity)
                if let oldWindow = cached.claudeScanWindow, let newWindow = delta.scanWindow {
                    state.cache.files[path]?.claudeScanWindow = oldWindow.appending(newWindow)
                }
                return true
            }
        }

        let parsed = try Self.parseClaudeFileCancellable(
            fileURL: url,
            range: state.range,
            providerFilter: state.providerFilter,
            pricingResolver: state.pricing,
            includeDayTotals: false,
            checkCancellation: state.checkCancellation)
        state.reportChanges?.record(cached?.claudeRows)
        state.reportChanges?.record(parsed.rows)
        let usage = Self.makeClaudeFileUsage(
            mtimeMs: mtimeMs,
            size: parsed.endOffset ?? 0,
            rows: parsed.rows,
            parsedBytes: parsed.parsedBytes,
            checkpointFingerprint: CostUsageJsonl.checkpointFingerprint(fileURL: url, offset: parsed.parsedBytes),
            finalAccount: parsed.finalAccount,
            fileIdentity: identity)
        state.cache.files[path] = usage
        state.cache.files[path]?.claudeScanWindow = parsed.scanWindow
        return true
    }

    private static func scanClaudeRoot(
        root: URL,
        state: ClaudeScanState,
        didProcessFile: (Bool) -> Void) throws
    {
        try state.checkCancellation?()
        let rootPath = root.path
        let rootCandidates = Self.claudeRootCandidates(for: rootPath)
        let prefixes = Set(rootCandidates).map { path in
            path.hasSuffix("/") ? path : "\(path)/"
        }
        let rootExists = rootCandidates.contains { FileManager.default.fileExists(atPath: $0) }

        guard rootExists else {
            let stale = state.cache.files.keys.filter { path in
                prefixes.contains(where: { path.hasPrefix($0) })
            }
            for path in stale {
                let removed = state.cache.files.removeValue(forKey: path)
                state.reportChanges?.record(removed?.claudeRows)
                state.changedPaths.insert(path)
            }
            return
        }

        // An append doesn't change its parent directory's mtime. Check each transcript.
        _ = try Self.walkTranscriptMetadata(root: root, provider: .claude, checkCancellation: state.checkCancellation) {
            metadata in
            guard metadata.isRegularFile, metadata.size > 0 else { return }
            try autoreleasepool {
                try didProcessFile(Self.processClaudeFile(metadata: metadata, state: state))
            }
        }
    }

    static func loadClaudeDaily(
        provider: UsageProvider,
        range: CostUsageDayRange,
        now: Date,
        options: Options,
        checkCancellation: CancellationCheck?) throws -> CostUsageDailyReport
    {
        let cacheURL = CostUsageCacheIO.cacheFileURL(provider: provider, cacheRoot: options.cacheRoot)
        let canResume = provider == .claude && !options.forceRescan
        let useResidentCache = canResume && options.refreshMinIntervalSeconds > 0
        var (cache, resuming, revision) = if canResume {
            CostUsageCacheIO.loadForScan(
                provider: provider, cacheRoot: options.cacheRoot, useResidentCache: useResidentCache)
        } else {
            (options.forceRescan ? CostUsageCache() : CostUsageCacheIO.load(
                provider: provider, cacheRoot: options.cacheRoot, persistMigration: false),
                false, CostUsageCacheIO.revision(for: cacheURL))
        }
        let canWriteChanges = canResume && !resuming && cache.lastScanUnixMs != 0
        var changedPaths: Set<String> = []
        var skipWrite = false
        let needsMigration = cache.lastScanUnixMs != 0 && !FileManager.default.fileExists(atPath: cacheURL.path)
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)

        let refreshMs = Int64(max(0, options.refreshMinIntervalSeconds) * 1000)
        let windowExpanded = Self.requestedWindowExpandsCache(range: range, cache: cache)
        let shouldRefresh = options.forceRescan || resuming
            || windowExpanded
            || refreshMs == 0
            || cache.lastScanUnixMs == 0
            || nowMs - cache.lastScanUnixMs > refreshMs

        let roots = self.defaultClaudeProjectsRoots(options: options)
        let providerFilter = options.claudeLogProviderFilter
        let supportingFiles = (Self.claudeSwapTimelineFiles()
            + [ModelsDevCache.cacheFileURL(cacheRoot: options.cacheRoot)]).map(Self.codexFileMetadata(fileURL:))
        let previousReport = useResidentCache && !resuming ? Self.claudeReportLock.withLock {
            Self.claudeReportMemo.flatMap { memo in
                memo.revision == revision && memo.range == range && memo.filter == providerFilter
                    && memo.supportingFiles == supportingFiles ? memo.report : nil
            }
        } : nil
        var reportChanges = previousReport.map { _ in ClaudeReportChanges() }
        let sameWindow = cache.scanSinceKey == range.scanSinceKey && cache.scanUntilKey == range.scanUntilKey
        let pricing = CostUsagePricing.ClaudePricingResolver(
            catalog: CostUsagePricing.modelsDevCatalog(now: now, cacheRoot: options.cacheRoot),
            cacheRoot: options.cacheRoot)

        if shouldRefresh {
            try checkCancellation?()
            let scanState = ClaudeScanState(
                cache: cache,
                range: range,
                providerFilter: providerFilter,
                windowExpanded: windowExpanded || resuming,
                pricing: pricing,
                checkCancellation: checkCancellation)
            scanState.reportChanges = reportChanges
            reportChanges = nil
            // Let the scan mutate the file dictionary without retaining the old backing storage.
            cache = CostUsageCache()

            var progress = CostUsageCheckpointProgress()
            for root in roots {
                try Self.scanClaudeRoot(root: root, state: scanState) { readFile in
                    if canResume, progress.shouldSave(readFile: readFile) {
                        CostUsageCacheIO.save(
                            provider: provider, cache: scanState.cache, cacheRoot: options.cacheRoot, checkpoint: true)
                    }
                }
            }
            try checkCancellation?()

            let stale = scanState.cache.files.keys.filter { !scanState.touched.contains($0) }
            for key in stale {
                let removed = scanState.cache.files.removeValue(forKey: key)
                scanState.reportChanges?.record(removed?.claudeRows)
            }
            reportChanges = scanState.reportChanges
            changedPaths = scanState.changedPaths.union(stale)
            cache = scanState.cache
            cache.roots = nil
            if previousReport == nil { cache.days = [:] }
            cache.scanSinceKey = range.scanSinceKey
            cache.scanUntilKey = range.scanUntilKey
            skipWrite = canWriteChanges && useResidentCache && !needsMigration
                && sameWindow && changedPaths.isEmpty
            // Checking an unchanged tree must not defer the next scan that discovers a change.
            if !skipWrite { cache.lastScanUnixMs = nowMs }
            try checkCancellation?()
        }

        if provider == .claude {
            CostUsageScanStatus.record(
                .claude, roots: roots, files: cache.files,
                at: Date(timeIntervalSince1970: Double(cache.lastScanUnixMs) / 1000))
        }
        let report = autoreleasepool {
            if let previousReport, var changes = reportChanges {
                if changes.days.isEmpty { return previousReport }
                let selection = changes.selectRows(in: cache)
                let refreshed = Self.buildClaudeReport(
                    cache: &cache, range: range, pricing: pricing,
                    selectedRows: selection, changedDays: changes.days)
                return Self.claudeReport(entries: (previousReport.data.filter { !changes.days.contains($0.date) }
                    + refreshed.data).sorted { $0.date < $1.date })
            }
            return Self.buildClaudeReport(cache: &cache, range: range, pricing: pricing)
        }
        if shouldRefresh {
            Self.pruneDays(cache: &cache, sinceKey: range.scanSinceKey, untilKey: range.scanUntilKey)
        }
        var savedRevision = revision
        if shouldRefresh || needsMigration {
            try checkCancellation?()
            // Release scratch pages from decoding and reconciliation before writing the cache.
            CostUsageScanExecutor.releaseFreeMallocPages()
            let saved = CostUsageCacheIO.finishScan(
                provider: provider, cache: cache, cacheRoot: options.cacheRoot, changedPaths: changedPaths,
                previous: canWriteChanges ? revision : nil, useResidentCache: useResidentCache,
                skipWrite: skipWrite)
            guard let saved else { return report }
            savedRevision = saved
        }
        if useResidentCache, savedRevision.snapshot.fileId != nil {
            let memo = ClaudeReportMemo(
                revision: savedRevision, range: range, filter: providerFilter,
                supportingFiles: supportingFiles, report: report)
            Self.claudeReportLock.withLock { Self.claudeReportMemo = memo }
        }
        return report
    }

    static func buildClaudeReportFromCache(
        cache: CostUsageCache,
        range: CostUsageDayRange,
        modelsDevCatalog: ModelsDevCatalog? = nil,
        modelsDevCacheRoot: URL? = nil,
        timeline: [(at: Int64, slot: Int)]? = nil) -> CostUsageDailyReport
    {
        var cache = cache
        return Self.buildClaudeReport(
            cache: &cache,
            range: range,
            pricing: .init(catalog: modelsDevCatalog, cacheRoot: modelsDevCacheRoot),
            timeline: timeline)
    }

    private static func buildClaudeReport(
        cache: inout CostUsageCache,
        range: CostUsageDayRange,
        pricing: CostUsagePricing.ClaudePricingResolver,
        timeline: [(at: Int64, slot: Int)]? = nil,
        selectedRows: [String: [Int]]? = nil,
        changedDays: Set<String>? = nil) -> CostUsageDailyReport
    {
        var entries: [CostUsageDailyReport.Entry] = []
        let costScale = 1_000_000_000.0
        var repricedCosts: [ClaudeDayModelKey: ClaudeRepricedCost] = [:]
        // day -> account -> model -> (tokens, cost); rows with no account land under "unknown".
        var accountDays: [String: [String: [String: (tokens: Int, cost: Double)]]] = [:]
        let timeline = timeline ?? Self.claudeSwapTimeline()

        var days: [String: [String: [Int]]] = [:]
        Self.forEachReconciledClaudeRow(cache: cache, includeIdentifiers: false, selectedRows: selectedRows) { row in
            guard changedDays?.contains(row.dayKey) != false else { return }
            var packed = days[row.dayKey]?[row.model] ?? [0, 0, 0, 0, 0, 0, 0, 0]
            packed[0] = (packed[safe: 0] ?? 0) + row.input
            packed[1] = (packed[safe: 1] ?? 0) + row.cacheRead
            packed[2] = (packed[safe: 2] ?? 0) + row.cacheCreate
            packed[3] = (packed[safe: 3] ?? 0) + row.output
            packed[4] = (packed[safe: 4] ?? 0) + row.costNanos
            packed[5] = (packed[safe: 5] ?? 0) + 1
            packed[6] = (packed[safe: 6] ?? 0) + ((row.costPriced ?? (row.costNanos > 0)) ? 1 : 0)
            packed[7] = (packed[safe: 7] ?? 0) + (row.cacheCreate1h ?? 0)
            days[row.dayKey, default: [:]][row.model] = packed
            guard CostUsageDayRange.isInRange(dayKey: row.dayKey, since: range.sinceKey, until: range.untilKey)
            else { return }
            let key = ClaudeDayModelKey(day: row.dayKey, model: row.model)
            var aggregate = repricedCosts[key] ?? ClaudeRepricedCost()
            aggregate.sampleCount += 1
            let isPriced = row.costPriced ?? (row.costNanos > 0)
            let currentPricingCost = pricing.costUSD(
                model: row.model, input: row.input, cacheRead: row.cacheRead, cacheCreation: row.cacheCreate,
                cacheCreation1h: row.cacheCreate1h ?? 0, output: row.output,
                date: row.timestampUnixMs.map { Date(timeIntervalSince1970: Double($0) / 1000) })
            let cost: Double? = if isPriced, row.costNanos == 0 {
                0
            } else if let currentPricingCost {
                currentPricingCost
            } else if isPriced {
                Double(row.costNanos) / costScale
            } else {
                nil
            }
            if let cost {
                aggregate.total += cost
            } else {
                aggregate.unresolved = true
            }
            repricedCosts[key] = aggregate
            let account = row.account
                ?? row.timestampUnixMs.flatMap { Self.claudeSwapSlot(at: $0, timeline: timeline) }
                ?? "unknown"
            let previous = accountDays[row.dayKey]?[account]?[row.model] ?? (0, 0)
            let tokens = row.input + row.cacheRead + row.cacheCreate + row.output
            accountDays[row.dayKey, default: [:]][account, default: [:]][row.model] =
                (previous.tokens + tokens, previous.cost + (cost ?? 0))
        }

        if let changedDays {
            for day in changedDays { cache.days[day] = days[day] }
        } else if cache.files.values.contains(where: { $0.claudeRows != nil }) {
            cache.days = days
        } else {
            days = cache.days
        }
        let dayKeys = days.keys.sorted().filter {
            CostUsageDayRange.isInRange(dayKey: $0, since: range.sinceKey, until: range.untilKey)
        }

        for day in dayKeys {
            guard let models = days[day] else { continue }
            let modelNames = models.keys.sorted()

            var dayInput = 0
            var dayOutput = 0
            var dayCacheRead = 0
            var dayCacheCreate = 0

            var breakdown: [CostUsageDailyReport.ModelBreakdown] = []
            var dayCost: Double = 0
            var dayCostSeen = false

            for model in modelNames {
                let packed = models[model] ?? [0, 0, 0, 0]
                let input = packed[safe: 0] ?? 0
                let cacheRead = packed[safe: 1] ?? 0
                let cacheCreate = packed[safe: 2] ?? 0
                let output = packed[safe: 3] ?? 0
                let sampleCount = packed[safe: 5] ?? 0
                let totalTokens = input + cacheRead + cacheCreate + output

                // Cache tokens are tracked separately; totalTokens includes input + cache.
                dayInput += input
                dayCacheRead += cacheRead
                dayCacheCreate += cacheCreate
                dayOutput += output

                let repricedCost = repricedCosts[ClaudeDayModelKey(day: day, model: model)]
                let currentPricingCost: Double? = if let repricedCost,
                                                     repricedCost.sampleCount == sampleCount,
                                                     !repricedCost.unresolved
                {
                    repricedCost.total
                } else {
                    nil
                }
                let cost = currentPricingCost
                breakdown.append(
                    CostUsageDailyReport.ModelBreakdown(
                        modelName: model,
                        costUSD: cost,
                        totalTokens: totalTokens))
                if let cost {
                    dayCost += cost
                    dayCostSeen = true
                }
            }

            let sortedBreakdown = Self.sortedModelBreakdowns(breakdown)

            let dayTotal = dayInput + dayCacheRead + dayCacheCreate + dayOutput
            let entryCost = dayCostSeen ? dayCost : nil
            entries.append(CostUsageDailyReport.Entry(
                date: day,
                inputTokens: dayInput,
                outputTokens: dayOutput,
                cacheReadTokens: dayCacheRead,
                cacheCreationTokens: dayCacheCreate,
                totalTokens: dayTotal,
                costUSD: entryCost,
                modelsUsed: modelNames,
                modelBreakdowns: sortedBreakdown,
                accountBreakdowns: (accountDays[day] ?? [:]).sorted { $0.key < $1.key }.map { account, models in
                    let sorted = models.sorted { $0.key < $1.key }
                    return .init(
                        modelName: account, costUSD: sorted.reduce(0) { $0 + $1.value.cost },
                        totalTokens: sorted.reduce(0) { $0 + $1.value.tokens },
                        modelBreakdowns: sorted.map {
                            .init(modelName: $0.key, costUSD: $0.value.cost, totalTokens: $0.value.tokens)
                        })
                }))

        }
        return Self.claudeReport(entries: entries)
    }

    private static func claudeReport(entries: [CostUsageDailyReport.Entry]) -> CostUsageDailyReport {
        var totalInput = 0
        var totalOutput = 0
        var totalCacheRead = 0
        var totalCacheCreate = 0
        var totalTokens = 0
        var totalCost: Double = 0
        var costSeen = false
        for entry in entries {
            totalInput += entry.inputTokens ?? 0
            totalOutput += entry.outputTokens ?? 0
            totalCacheRead += entry.cacheReadTokens ?? 0
            totalCacheCreate += entry.cacheCreationTokens ?? 0
            totalTokens += entry.totalTokens ?? 0
            if let cost = entry.costUSD {
                totalCost += cost
                costSeen = true
            }
        }
        let summary: CostUsageDailyReport.Summary? = entries.isEmpty
            ? nil
            : CostUsageDailyReport.Summary(
                totalInputTokens: totalInput,
                totalOutputTokens: totalOutput,
                cacheReadTokens: totalCacheRead,
                cacheCreationTokens: totalCacheCreate,
                totalTokens: totalTokens,
                totalCostUSD: costSeen ? totalCost : nil)

        return CostUsageDailyReport(data: entries, summary: summary)
    }
}

extension CostUsageScanner.ClaudeTranscriptLine {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let type = try fields.decodeIfPresent(String.self, forKey: .type)
        guard type == "assistant" else {
            self.init(type: type, timestamp: nil, isSidechain: nil, requestId: nil, request_id: nil,
                      sessionId: nil, session_id: nil, metadata: nil, message: nil)
            return
        }
        try self.init(
            type: type,
            timestamp: fields.decodeIfPresent(String.self, forKey: .timestamp),
            isSidechain: fields.decodeIfPresent(Bool.self, forKey: .isSidechain),
            requestId: fields.decodeIfPresent(String.self, forKey: .requestId),
            request_id: fields.decodeIfPresent(String.self, forKey: .request_id),
            sessionId: fields.decodeIfPresent(String.self, forKey: .sessionId),
            session_id: fields.decodeIfPresent(String.self, forKey: .session_id),
            metadata: fields.decodeIfPresent(Metadata.self, forKey: .metadata),
            message: fields.decodeIfPresent(Message.self, forKey: .message))
    }

    private enum CodingKeys: String, CodingKey {
        case type, timestamp, isSidechain, requestId, request_id, sessionId, session_id, metadata, message
    }
}
