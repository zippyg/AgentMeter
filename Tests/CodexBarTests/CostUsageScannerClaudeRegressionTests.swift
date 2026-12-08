import Darwin
import Foundation
import Testing
@testable import CodexBarCore

struct CostUsageScannerClaudeRegressionTests {
    @Test(.enabled(if: geteuid() != 0))
    func unreadableClaudeDirectoryPreservesCachedDays() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }
        let day = try env.makeLocalNoon(year: 2026, month: 12, day: 7)
        let timestamp = env.isoString(for: day)
        let transcript = try env.writeClaudeProjectFile(relativePath: "hidden-by-permissions/a.jsonl", contents: """
            {"type":"assistant","timestamp":"\(timestamp)","sessionId":"perms","message":{"model":"claude-sonnet-4-6","id":"msg-perms","usage":{"input_tokens":10,"output_tokens":2}}}

            """)
        let directory = transcript.deletingLastPathComponent()
        let fm = FileManager.default
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        let options = CostUsageScanner.Options(claudeProjectsRoots: [env.claudeProjectsRoot], cacheRoot: env.cacheRoot)
        func scan(after seconds: TimeInterval) -> CostUsageDailyReport {
            CostUsageScanner.loadDailyReport(
                provider: .claude, since: day, until: day, now: day.addingTimeInterval(seconds), options: options)
        }

        let first = scan(after: 0)
        try #require(first.summary?.totalTokens == 12)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: directory.path)
        let partial = scan(after: 301)
        #expect(partial.summary == first.summary)
        #expect(partial.data == first.data)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try fm.removeItem(at: transcript)
        #expect(scan(after: 602).data.isEmpty)
    }

    @Test
    func incrementalScanSkipsUnchangedPrefixesAndRescansReplacements() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }
        let day = try env.makeLocalNoon(year: 2026, month: 6, day: 9)
        func row(_ id: String, _ tokens: Int) -> Data {
            Data(Self.usageLine(id: id, tokens: tokens, timestamp: env.isoString(for: day)).utf8)
        }

        let file = try env.writeClaudeProjectFile(
            relativePath: "p/live.jsonl", contents: String(decoding: row("a", 10), as: UTF8.self))
        let stamp = Date(timeIntervalSince1970: 1_780_000_000)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: file.path)
        var options = CostUsageScanner.Options(claudeProjectsRoots: [env.claudeProjectsRoot], cacheRoot: env.cacheRoot)
        options.refreshMinIntervalSeconds = 0
        func inputTokens() -> Int? {
            CostUsageScanner.loadDailyReport(
                provider: .claude, since: day, until: day, now: day, options: options).summary?.totalInputTokens
        }
        #expect(inputTokens() == 10)

        // Change the prefix under the same size and mtime. Any unintended prefix read changes the result.
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: row("a", 99))
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: file.path)
        #expect(inputTokens() == 10)
        try handle.seekToEnd()
        try handle.write(contentsOf: row("b", 20))
        // Growth on the same inode must see the rewritten 99-token row as well as the new 20-token row.
        #expect(inputTokens() == 119)
        try handle.truncate(atOffset: 0)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: row("c", 40))
        try handle.close()
        #expect(inputTokens() == 40)

        // Atomic replacement gives the path a new inode and a size larger than the previous file.
        try (row("d", 50) + row("e", 60)).write(to: file, options: .atomic)
        #expect(inputTokens() == 110)
    }

    @Test
    func claudeIncrementalScanDetectsARewriteInTheMiddle() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }
        let day = try env.makeLocalNoon(year: 2026, month: 6, day: 9)
        let timestamp = env.isoString(for: day)
        let row = Self.usageLine(id: "middle", tokens: 10, timestamp: timestamp)
        let token = try #require(row.range(of: "10}}"))
        let head = String(repeating: " ", count: 600) + "\n"
        let tokenOffset = head.utf8.count + row[..<token.lowerBound].utf8.count
        let tail = String(repeating: " ", count: 2 * tokenOffset - head.utf8.count - row.utf8.count - 1)
        let file = try env.writeClaudeProjectFile(relativePath: "p/rewrite.jsonl", contents: head + row + tail + "\n")
        var options = CostUsageScanner.Options(claudeProjectsRoots: [env.claudeProjectsRoot], cacheRoot: env.cacheRoot)
        options.refreshMinIntervalSeconds = 0
        func total() -> Int? {
            CostUsageScanner.loadDailyReport(
                provider: .claude, since: day, until: day, now: day, options: options).summary?.totalInputTokens
        }
        #expect(total() == 10)

        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(tokenOffset))
        try handle.write(contentsOf: Data("90".utf8))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(Self.usageLine(id: "new", tokens: 20, timestamp: timestamp).utf8))
        #expect(total() == 110)
    }

    private static func usageLine(id: String, tokens: Int, timestamp: String) -> String {
        #"{"type":"assistant","timestamp":"\#(timestamp)","message":{"id":"\#(id)","model":"claude-sonnet-4-5","usage":{"input_tokens":\#(tokens)}},"sessionId":"synthetic"}"# + "\n"
    }

    typealias ClaudeUsageRow = CostUsageScanner.ClaudeUsageRow

    // Reference from the scanner before eb329d1 introduced the hash index.
    private enum ClaudeRowKey: Hashable {
        case request(message: String, request: String)
        case session(session: String, message: String)
    }

    private static func claudeCanonicalRowKey(_ row: ClaudeUsageRow) -> ClaudeRowKey? {
        guard let messageID = row.messageId else { return nil }
        // Copied fork history keeps request IDs even when the session ID changes.
        if let requestID = row.requestId { return .request(message: messageID, request: requestID) }
        if let sessionID = row.sessionId { return .session(session: sessionID, message: messageID) }
        return nil
    }

    private static func claudeRowWins(
        lhs: (path: String, row: ClaudeUsageRow),
        rhs: (path: String, row: ClaudeUsageRow)) -> Bool
    {
        if lhs.row.isSidechain != rhs.row.isSidechain {
            return rhs.row.isSidechain
        }
        if lhs.row.pathRole != rhs.row.pathRole {
            return rhs.row.pathRole == .subagent
        }
        return lhs.path < rhs.path
    }

    static func forEachLegacyReconciledClaudeRow(cache: CostUsageCache, visit: (ClaudeUsageRow) -> Void) {
        var winners: [ClaudeRowKey: (path: String, index: Int)] = [:]
        // Only request-less rows need aliases. Most current logs always include request IDs.
        var unresolved: Set<ClaudeRowKey> = []
        for file in cache.files.values {
            guard let rows = file.claudeRows else { continue }
            for row in rows where row.requestId == nil {
                if let key = Self.claudeCanonicalRowKey(row) { unresolved.insert(key) }
            }
        }
        var sessionRequests: [ClaudeRowKey: ClaudeRowKey] = [:]
        if !unresolved.isEmpty {
            for file in cache.files.values {
                guard let rows = file.claudeRows else { continue }
                for row in rows {
                    guard row.requestId != nil, let sessionID = row.sessionId, let messageID = row.messageId
                    else { continue }
                    let sessionKey = ClaudeRowKey.session(session: sessionID, message: messageID)
                    guard unresolved.contains(sessionKey), let requestKey = Self.claudeCanonicalRowKey(row)
                    else { continue }
                    if let oldRequest = sessionRequests[sessionKey], oldRequest != requestKey {
                        // Ambiguous mappings keep the request-less row separate.
                        sessionRequests.removeValue(forKey: sessionKey)
                        unresolved.remove(sessionKey)
                    } else {
                        sessionRequests[sessionKey] = requestKey
                    }
                }
            }
        }

        func resolvedKey(_ row: ClaudeUsageRow) -> ClaudeRowKey? {
            guard let key = Self.claudeCanonicalRowKey(row) else { return nil }
            return row.requestId == nil ? sessionRequests[key] ?? key : key
        }

        let paths = cache.files.keys.sorted()
        for path in paths {
            guard let fileRows = cache.files[path]?.claudeRows else { continue }
            for (index, row) in fileRows.enumerated() {
                guard let canonicalKey = resolvedKey(row) else {
                    visit(row)
                    continue
                }
                if let existing = winners[canonicalKey],
                   let existingRow = cache.files[existing.path]?.claudeRows?[existing.index],
                   !Self.claudeRowWins(lhs: (path, row), rhs: (existing.path, existingRow))
                {
                    continue
                }
                winners[canonicalKey] = (path, index)
            }
        }

        // Keep traversal deterministic without sorting a second copy of every message key.
        for path in paths {
            guard let fileRows = cache.files[path]?.claudeRows else { continue }
            for (index, row) in fileRows.enumerated() {
                guard let key = resolvedKey(row), let winner = winners[key],
                      winner.path == path, winner.index == index else { continue }
                visit(row)
            }
        }
    }

    @Test
    func claudeCachedTotalsMatchTheOriginalRowPathThroughTranscriptChanges() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }
        let day = try env.makeLocalNoon(year: 2026, month: 6, day: 9)
        let nextDay = day.addingTimeInterval(86_400)
        let range = CostUsageScanner.CostUsageDayRange(since: day, until: nextDay)
        let options = CostUsageScanner.Options(
            claudeProjectsRoots: [env.claudeProjectsRoot], cacheRoot: env.cacheRoot,
            claudeLogProviderFilter: .excludeVertexAI)

        func row(
            _ id: String, _ tokens: Int, model: String = "claude-sonnet-4-5",
            date: Date, request: Bool = true, session: String = "original", sidechain: Bool = false)
            -> String
        {
            let requestField = request ? #""request_id":"req_\#(id)","# : ""
            return #"{"type":"assistant","timestamp":"\#(env.isoString(for: date))",\#(requestField)"isSidechain":\#(sidechain),"metadata":{"sessionId":"\#(session)"},"message":{"id":"\#(id)","model":"\#(model)","usage":{"input_tokens":\#(tokens),"output_tokens":7,"cache_read_input_tokens":11,"cache_creation_input_tokens":13,"cache_creation":{"ephemeral_1h_input_tokens":5}}}}"# + "\n"
        }

        let shared = row("shared", 10, date: nextDay, request: false)
        let a = try env.writeClaudeProjectFile(
            relativePath: "project/a.jsonl",
            contents: shared + row("removed", 20, model: "claude-opus-4-5", date: nextDay))
        let b = try env.writeClaudeProjectFile(
            relativePath: "project/b.jsonl",
            contents: row("shared", 99, date: day) + row("resumed", 30, date: day)
                + row("vertex", 999, date: day).replacingOccurrences(
                    of: #""sessionId":"original""#, with: #""sessionId":"original","g\u0063p":true"#))
        let sub = try env.writeClaudeProjectFile(
            relativePath: "project/thread/subagents/c.jsonl",
            contents: row("shared", 199, date: day, session: "fork", sidechain: true)
                + row("sub", 40, model: "claude-opus-4-5", date: nextDay, sidechain: true))

        var now = nextDay
        func compare() {
            now = now.addingTimeInterval(301)
            let reference = CostUsageScanner.$useLegacyClaudeLineDecoder.withValue(true) {
                var reference = CostUsageCache()
                for file in [a, b, sub] {
                    let rows = CostUsageScanner.parseClaudeFile(
                        fileURL: file, range: range, providerFilter: .excludeVertexAI).rows
                    reference.files[file.path] = .init(
                        mtimeUnixMs: 0, size: 0, days: [:], claudeRows: rows)
                }
                return reference
            }
            let expected = Self.legacyClaudeReport(cache: reference, range: range)
            let actual = CostUsageScanner.loadDailyReport(
                provider: .claude, since: day, until: nextDay, now: now, options: options)
            #expect(!expected.data.isEmpty)
            #expect(actual.data == expected.data)
            #expect(actual.summary == expected.summary)
        }

        compare()

        let compact = try FileHandle(forWritingTo: a)
        try compact.truncate(atOffset: 0)
        try compact.write(contentsOf: Data(shared.utf8))
        try compact.close()
        compare()

        let append = try FileHandle(forWritingTo: b)
        try append.seekToEnd()
        try append.write(contentsOf: Data((
            row("resumed", 60, date: nextDay) + row("new", 70, model: "claude-opus-4-5", date: nextDay)).utf8))
        try append.close()
        compare()

        // Removing the request-bearing copy restores the request-less winner from another day.
        try FileManager.default.removeItem(at: b)
        compare()
        compare()
    }

    static func legacyClaudeReport(
        cache: CostUsageCache, range: CostUsageScanner.CostUsageDayRange, cacheRoot: URL? = nil)
        -> CostUsageDailyReport
    {
        var rows: [ClaudeUsageRow] = []
        Self.forEachLegacyReconciledClaudeRow(cache: cache) { row in
            // The old reconciliation has already selected the rows. Erase the keys so the
            // shared report code consumes them once in the original traversal order.
            rows.append(.init(
                dayKey: row.dayKey, model: row.model, sessionId: row.sessionId, messageId: nil,
                requestId: nil, timestampUnixMs: row.timestampUnixMs, isSidechain: row.isSidechain,
                pathRole: row.pathRole, input: row.input, cacheRead: row.cacheRead, cacheCreate: row.cacheCreate,
                cacheCreate1h: row.cacheCreate1h, output: row.output, costNanos: row.costNanos,
                costPriced: row.costPriced, account: row.account))
        }
        var reference = cache
        reference.files = ["selected": .init(mtimeUnixMs: 0, size: 0, days: [:], claudeRows: .init(rows))]
        return CostUsageScanner.buildClaudeReportFromCache(
            cache: reference, range: range, modelsDevCacheRoot: cacheRoot)
    }

    @Test
    func claudeReconciliationKeepsDifferentIDsWithTheSameHash() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }
        let day = try env.makeLocalNoon(year: 2026, month: 6, day: 9)
        let range = CostUsageScanner.CostUsageDayRange(since: day, until: day)
        let timestamp = env.isoString(for: day)
        var cache = CostUsageCache()
        for (path, lines) in [
            ("a", Self.usageLine(id: "a", tokens: 10, timestamp: timestamp)),
            ("b", Self.usageLine(id: "b", tokens: 20, timestamp: timestamp)),
            ("c", Self.usageLine(id: "b", tokens: 99, timestamp: timestamp)),
        ] {
            let file = try env.writeClaudeProjectFile(relativePath: "p/\(path).jsonl", contents: lines)
            let rows = CostUsageScanner.parseClaudeFile(fileURL: file, range: range, providerFilter: .all).rows
            cache.files[file.path] = .init(mtimeUnixMs: 0, size: 0, days: [:], claudeRows: rows)
        }
        CostUsageCacheIO.save(provider: .claude, cache: cache, cacheRoot: env.cacheRoot)
        cache = try CostUsageCacheIO.read(at: CostUsageCacheIO.cacheFileURL(provider: .claude, cacheRoot: env.cacheRoot))
        #expect(cache.files.count == 3)
        var selected: [String] = []
        var hashed: Set<CostUsageScanner.ClaudeDigestKey> = []
        CostUsageScanner.forEachReconciledClaudeRow(cache: cache, hashRowKey: { key in
            hashed.insert(key)
            return 0
        }) { row in
            selected.append("\(row.messageId ?? ""):\(row.input)")
        }
        #expect(hashed.count == 2)
        #expect(selected == ["a:10", "b:20"])
    }

    @Test
    func narrowClaudeDecoderSkipsNonAssistantPayloads() throws {
        let decoder = JSONDecoder()
        for json in [
            #"{"type":"progress","data":{"message":{"type":"assistant","usage":{}}}}"#,
            #"{"type":"user","timestamp":0,"message":{"usage":"ignored"},"toolUseResult":{"usage":{}}}"#,
            #"{"type":"assistant","message":{"usage":null}}"#,
            #"{"data":{"type":"assistant","usage":{}}}"#,
        ] {
            let line = try decoder.decode(CostUsageScanner.ClaudeTranscriptLine.self, from: Data(json.utf8))
            #expect(line.timestamp == nil)
            #expect(line.message?.usage == nil)
        }
    }

    @Test
    func claudeVertexByteSearchFindsMixedCaseAndEscapes() {
        for text in ["VeRtEx", "GCP", #"g\u0063p"#] {
            #expect(CostUsageScanner.mayContainClaudeVertexMetadata(Data(text.utf8)))
        }
        for text in ["", "g", "Gx", "VeRte", "|u", "anthropic"] {
            #expect(!CostUsageScanner.mayContainClaudeVertexMetadata(Data(text.utf8)))
        }
    }

    @Test
    func narrowClaudeDecoderMatchesLegacyFieldCoercion() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }
        let day = try env.makeLocalNoon(year: 2026, month: 6, day: 9)
        let range = CostUsageScanner.CostUsageDayRange(since: day, until: day)
        let base = Self.usageLine(id: "a", tokens: 10, timestamp: env.isoString(for: day))
        let rawUsage = #""input_tokens":10"#
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let usageShapes = [
            rawUsage,
            #""input_tokens":12.9,"output_tokens":true"#,
            #""input_tokens":10,"input_tokens":30"#,
            #""input_tokens":10,"input_\u0074okens":30"#,
            #""input_tokens":"500","output_tokens":7"#,
            #""input_tokens":null,"cache_read_input_tokens":null,"output_tokens":7"#,
            #""input_tokens":10,"cache_creation_input_tokens":15,"cache_creation":null"#,
            #""input_tokens":10,"cache_creation_input_tokens":15,"cache_creation":{"ephemeral_1h_input_tokens":22}"#,
        ]
        let lines = usageShapes.map { base.replacingOccurrences(of: rawUsage, with: $0) } + [
            base.replacingOccurrences(of: #""sessionId":"synthetic""#, with: #""isSidechain":2"#),
            base.replacingOccurrences(of: #""sessionId":"synthetic""#, with: #""metadata":false"#),
            base.replacingOccurrences(of: #""id":"a","#, with: ""),
            base.replacingOccurrences(
                of: #""id":"a","#, with: #""id":"a\u0062","#)
                .replacingOccurrences(of: #""sessionId":"synthetic""#,
                                      with: #""sessionId":"s\u0079nthetic","requestId":"req_\u0063""#),
        ]
        for line in lines {
            let file = try env.writeClaudeProjectFile(relativePath: "p/numeric.jsonl", contents: line)
            for filter in [CostUsageScanner.ClaudeLogProviderFilter.all, .excludeVertexAI] {
                let old = CostUsageScanner.$useLegacyClaudeLineDecoder.withValue(true) {
                    CostUsageScanner.parseClaudeFile(fileURL: file, range: range, providerFilter: filter)
                }
                let current = CostUsageScanner.parseClaudeFile(fileURL: file, range: range, providerFilter: filter)
                #expect(try encoder.encode(current.rows) == encoder.encode(old.rows), Comment(rawValue: line))
            }
        }
    }

    @Test
    func claudeScanRecordsTheEndItReadWhenAWriteFollowsStat() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }
        let day = try env.makeLocalNoon(year: 2026, month: 6, day: 9)
        let range = CostUsageScanner.CostUsageDayRange(since: day, until: day)
        let timestamp = env.isoString(for: day)
        let first = Self.usageLine(id: "a", tokens: 10, timestamp: timestamp)
        let appended = Self.usageLine(id: "b", tokens: 20, timestamp: timestamp).dropLast()
            .replacingOccurrences(of: #""id":"b","#, with: "")
        let file = try env.writeClaudeProjectFile(relativePath: "racing.jsonl", contents: first)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()

        var options = CostUsageScanner.Options(claudeProjectsRoots: [env.claudeProjectsRoot], cacheRoot: env.cacheRoot)
        options.refreshMinIntervalSeconds = 0
        var checks = 0
        let initial = try CostUsageScanner.loadClaudeDaily(
            provider: .claude, range: range, now: day, options: options, checkCancellation: {
                checks += 1
                // Refresh, root, file enumeration, per-file processing, then the two chunk checks.
                if checks == 6 { try handle.write(contentsOf: Data(appended.utf8)) }
            })
        #expect(initial.summary?.totalInputTokens == 30)
        let cached = try #require(CostUsageCacheIO.load(provider: .claude, cacheRoot: env.cacheRoot).files.values.first)
        #expect(cached.size == Int64(first.utf8.count + appended.utf8.count))
        #expect(cached.parsedBytes == Int64(first.utf8.count))

        let next = "\n" + Self.usageLine(id: "c", tokens: 40, timestamp: timestamp)
        try handle.write(contentsOf: Data(next.utf8))
        let grown = CostUsageScanner.loadDailyReport(provider: .claude, since: day, until: day, options: options)
        #expect(grown.summary?.totalInputTokens == 70)
    }

    @Test
    func claudeRetriesAnIncompleteReadWithoutReplayingKeylessRows() throws {
        struct ReadError: Error {}
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }
        let day = try env.makeLocalNoon(year: 2026, month: 6, day: 9)
        let range = CostUsageScanner.CostUsageDayRange(since: day, until: day)
        let timestamp = env.isoString(for: day)
        let first = Self.usageLine(id: "a", tokens: 10, timestamp: timestamp)
        let file = try env.writeClaudeProjectFile(relativePath: "read-error.jsonl", contents: first)
        var options = CostUsageScanner.Options(claudeProjectsRoots: [env.claudeProjectsRoot], cacheRoot: env.cacheRoot)
        options.refreshMinIntervalSeconds = 0
        func total() -> Int? {
            CostUsageScanner.loadDailyReport(
                provider: .claude, since: day, until: day, now: day, options: options).summary?.totalInputTokens
        }
        #expect(total() == 10)
        let appended = Self.usageLine(id: "b", tokens: 20, timestamp: timestamp)
            .replacingOccurrences(of: #""id":"b","#, with: "")
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        let padding = String(repeating: " ", count: 256 * 1024) + "\n"
        try handle.write(contentsOf: Data((
            appended + padding + Self.usageLine(id: "c", tokens: 40, timestamp: timestamp)).utf8))
        try handle.close()

        var checks = 0
        let interrupted = try CostUsageScanner.loadClaudeDaily(
            provider: .claude, range: range, now: day, options: options, checkCancellation: {
                checks += 1
                if checks == 7 { throw ReadError() }
            })
        #expect(interrupted.summary?.totalInputTokens == 30)
        #expect(total() == 70)
    }

    @Test
    func unterminatedClaudeRecordsAreRetriedAndCountedOnce() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }
        let day = try env.makeLocalNoon(year: 2026, month: 6, day: 9)
        let timestamp = env.isoString(for: day)
        let first = Self.usageLine(id: "a", tokens: 10, timestamp: timestamp)
        // Older records may have no message ID, so reconciliation cannot hide duplicate counts.
        let last = Self.usageLine(id: "b", tokens: 20, timestamp: timestamp)
            .replacingOccurrences(of: #""id":"b","#, with: "")
        let split = last.index(last.endIndex, offsetBy: -5)
        let file = try env.writeClaudeProjectFile(relativePath: "p/live.jsonl", contents: first + last[..<split])
        var options = CostUsageScanner.Options(claudeProjectsRoots: [env.claudeProjectsRoot], cacheRoot: env.cacheRoot)
        options.refreshMinIntervalSeconds = 0
        func inputTokens() -> Int? {
            CostUsageScanner.loadDailyReport(
                provider: .claude, since: day, until: day, now: day, options: options).summary?.totalInputTokens
        }
        func checkpoint() -> Int64? {
            // The temporary directory can be presented as either /var or /private/var.
            CostUsageCacheIO.load(provider: .claude, cacheRoot: env.cacheRoot).files.values.first?.parsedBytes
        }

        #expect(inputTokens() == 10)
        #expect(checkpoint() == Int64(first.utf8.count))
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(last[split...].dropLast().utf8))
        #expect(inputTokens() == 30)
        #expect(checkpoint() == Int64(first.utf8.count))
        #expect(inputTokens() == 30)

        try handle.write(contentsOf: Data(("\n" + Self.usageLine(id: "c", tokens: 40, timestamp: timestamp)).utf8))
        #expect(inputTokens() == 70)
    }

    @Test
    func `parseClaudeFile snapshots keep the last streaming chunk`() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }

        let day = try env.makeLocalNoon(year: 2025, month: 12, day: 21)
        let iso0 = env.isoString(for: day)
        let iso1 = env.isoString(for: day.addingTimeInterval(1))

        let fileURL = try env.writeClaudeProjectFile(
            relativePath: "project-a/parse-stream-last.jsonl",
            contents: env.jsonl([
                [
                    "type": "assistant",
                    "timestamp": iso0,
                    "sessionId": "parse-session",
                    "requestId": "req_parse_stream",
                    "isSidechain": false,
                    "message": [
                        "id": "msg_parse_stream",
                        "model": "claude-sonnet-4-20250514",
                        "usage": [
                            "input_tokens": 50,
                            "cache_creation_input_tokens": 5,
                            "cache_read_input_tokens": 0,
                            "output_tokens": 7,
                        ],
                    ],
                ],
                [
                    "type": "assistant",
                    "timestamp": iso1,
                    "sessionId": "parse-session",
                    "requestId": "req_parse_stream",
                    "isSidechain": false,
                    "message": [
                        "id": "msg_parse_stream",
                        "model": "claude-sonnet-4-20250514",
                        "usage": [
                            "input_tokens": 50,
                            "cache_creation_input_tokens": 5,
                            "cache_read_input_tokens": 0,
                            "output_tokens": 19,
                        ],
                    ],
                ],
            ]))

        let parsed = CostUsageScanner.parseClaudeFile(
            fileURL: fileURL,
            range: CostUsageScanner.CostUsageDayRange(since: day, until: day),
            providerFilter: .all)

        #expect(parsed.rows.count == 1)
        #expect(parsed.rows[0].sessionId == "parse-session")
        #expect(parsed.rows[0].messageId == "msg_parse_stream")
        #expect(parsed.rows[0].requestId == "req_parse_stream")
        #expect(parsed.rows[0].output == 19)
    }

    @Test
    func `parseClaudeFile snapshots keep missing id rows distinct`() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }

        let day = try env.makeLocalNoon(year: 2025, month: 12, day: 21)
        let iso0 = env.isoString(for: day)
        let iso1 = env.isoString(for: day.addingTimeInterval(1))

        let fileURL = try env.writeClaudeProjectFile(
            relativePath: "project-a/parse-missing-ids.jsonl",
            contents: env.jsonl([
                [
                    "type": "assistant",
                    "timestamp": iso0,
                    "message": [
                        "model": "claude-sonnet-4-20250514",
                        "usage": [
                            "input_tokens": 11,
                            "cache_creation_input_tokens": 0,
                            "cache_read_input_tokens": 0,
                            "output_tokens": 3,
                        ],
                    ],
                ],
                [
                    "type": "assistant",
                    "timestamp": iso1,
                    "message": [
                        "model": "claude-sonnet-4-20250514",
                        "usage": [
                            "input_tokens": 13,
                            "cache_creation_input_tokens": 0,
                            "cache_read_input_tokens": 0,
                            "output_tokens": 5,
                        ],
                    ],
                ],
            ]))

        let parsed = CostUsageScanner.parseClaudeFile(
            fileURL: fileURL,
            range: CostUsageScanner.CostUsageDayRange(since: day, until: day),
            providerFilter: .all)

        #expect(parsed.rows.count == 2)
        #expect(parsed.rows.map(\.input).sorted() == [11, 13])
        #expect(parsed.rows.allSatisfy { $0.messageId == nil && $0.requestId == nil })
    }

    @Test
    func `claude opus 4 7 issue row gets priced`() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }

        let day = try env.makeLocalNoon(year: 2026, month: 4, day: 23)
        let fileURL = try env.writeClaudeProjectFile(
            relativePath: "project-a/opus-47.jsonl",
            contents: env.jsonl([
                [
                    "message": [
                        "model": "claude-opus-4-7",
                        "id": "msg_01NrvWoSMk2Eig6vkCgyRZqc",
                        "type": "message",
                        "role": "assistant",
                        "usage": [
                            "input_tokens": 6,
                            "cache_creation_input_tokens": 1389,
                            "cache_read_input_tokens": 50352,
                            "output_tokens": 3922,
                        ],
                    ],
                    "requestId": "req_011CaLLcFQD712ZnCTxHFk71",
                    "type": "assistant",
                    "timestamp": "2026-04-23T07:51:34.428Z",
                    "sessionId": "39d4b923-8273-4c35-ad9c-e098395286f1",
                ],
            ]))

        let parsed = CostUsageScanner.parseClaudeFile(
            fileURL: fileURL,
            range: CostUsageScanner.CostUsageDayRange(since: day, until: day),
            providerFilter: .all)

        #expect(parsed.rows.count == 1)
        #expect(parsed.rows[0].model == "claude-opus-4-7")
        #expect(parsed.rows[0].input == 6)
        #expect(parsed.rows[0].cacheCreate == 1389)
        #expect(parsed.rows[0].cacheRead == 50352)
        #expect(parsed.rows[0].output == 3922)

        let expected = 0.13193725
        #expect(abs((Double(parsed.rows[0].costNanos) / 1_000_000_000) - expected) < 0.000000001)
    }

    /// Regression for https://github.com/steipete/CodexBar/issues/1210: an Opus 4.8 row
    /// priced to an empty cost because the built-in Claude pricing table had no
    /// claude-opus-4-8 entry (used when the models.dev cache is missing/stale).
    @Test
    func `claude opus 4 8 issue row gets priced`() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }

        let day = try env.makeLocalNoon(year: 2026, month: 5, day: 29)
        let fileURL = try env.writeClaudeProjectFile(
            relativePath: "project-a/opus-48.jsonl",
            contents: env.jsonl([
                [
                    "message": [
                        "model": "claude-opus-4-8",
                        "id": "msg_01NrvWoSMk2Eig6vkCgyRZqc",
                        "type": "message",
                        "role": "assistant",
                        "usage": [
                            "input_tokens": 6,
                            "cache_creation_input_tokens": 1389,
                            "cache_read_input_tokens": 50352,
                            "output_tokens": 3922,
                        ],
                    ],
                    "requestId": "req_011CaLLcFQD712ZnCTxHFk71",
                    "type": "assistant",
                    "timestamp": "2026-05-29T07:51:34.428Z",
                    "sessionId": "39d4b923-8273-4c35-ad9c-e098395286f1",
                ],
            ]))

        let parsed = CostUsageScanner.parseClaudeFile(
            fileURL: fileURL,
            range: CostUsageScanner.CostUsageDayRange(since: day, until: day),
            providerFilter: .all)

        #expect(parsed.rows.count == 1)
        #expect(parsed.rows[0].model == "claude-opus-4-8")
        #expect(parsed.rows[0].input == 6)
        #expect(parsed.rows[0].cacheCreate == 1389)
        #expect(parsed.rows[0].cacheRead == 50352)
        #expect(parsed.rows[0].output == 3922)

        let expected = 0.13193725
        #expect(abs((Double(parsed.rows[0].costNanos) / 1_000_000_000) - expected) < 0.000000001)
    }

    @Test
    func `claude streaming keeps the last cumulative chunk`() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }

        let day = try env.makeLocalNoon(year: 2025, month: 12, day: 21)
        let iso0 = env.isoString(for: day)
        let iso1 = env.isoString(for: day.addingTimeInterval(1))
        let iso2 = env.isoString(for: day.addingTimeInterval(2))

        let model = "claude-sonnet-4-20250514"
        let sessionId = "session-stream-last-wins"
        let messageId = "msg_stream_last_wins"
        let requestId = "req_stream_last_wins"

        let chunk1: [String: Any] = [
            "type": "assistant",
            "timestamp": iso0,
            "sessionId": sessionId,
            "requestId": requestId,
            "isSidechain": false,
            "message": [
                "id": messageId,
                "model": model,
                "usage": [
                    "input_tokens": 120,
                    "cache_creation_input_tokens": 10,
                    "cache_read_input_tokens": 5,
                    "output_tokens": 12,
                ],
            ],
        ]
        let chunk2: [String: Any] = [
            "type": "assistant",
            "timestamp": iso1,
            "sessionId": sessionId,
            "requestId": requestId,
            "isSidechain": false,
            "message": [
                "id": messageId,
                "model": model,
                "usage": [
                    "input_tokens": 120,
                    "cache_creation_input_tokens": 10,
                    "cache_read_input_tokens": 5,
                    "output_tokens": 48,
                ],
            ],
        ]
        let chunk3: [String: Any] = [
            "type": "assistant",
            "timestamp": iso2,
            "sessionId": sessionId,
            "requestId": requestId,
            "isSidechain": false,
            "message": [
                "id": messageId,
                "model": model,
                "usage": [
                    "input_tokens": 120,
                    "cache_creation_input_tokens": 10,
                    "cache_read_input_tokens": 5,
                    "output_tokens": 90,
                ],
            ],
        ]

        _ = try env.writeClaudeProjectFile(
            relativePath: "project-a/stream-last-wins.jsonl",
            contents: env.jsonl([chunk1, chunk2, chunk3]))

        var options = CostUsageScanner.Options(
            codexSessionsRoot: nil,
            claudeProjectsRoots: [env.claudeProjectsRoot],
            cacheRoot: env.cacheRoot)
        options.refreshMinIntervalSeconds = 0

        let report = CostUsageScanner.loadDailyReport(
            provider: .claude,
            since: day,
            until: day,
            now: day,
            options: options)

        #expect(report.data.count == 1)
        #expect(report.data[0].inputTokens == 120)
        #expect(report.data[0].cacheCreationTokens == 10)
        #expect(report.data[0].cacheReadTokens == 5)
        #expect(report.data[0].outputTokens == 90)
        #expect(report.data[0].totalTokens == 225)
    }

    @Test
    func `claude cross file dedup prefers parent and keeps unique sidechain rows`() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }

        let day = try env.makeLocalNoon(year: 2025, month: 12, day: 22)
        let iso0 = env.isoString(for: day)
        let iso1 = env.isoString(for: day.addingTimeInterval(1))
        let iso2 = env.isoString(for: day.addingTimeInterval(2))
        let iso3 = env.isoString(for: day.addingTimeInterval(3))

        let model = "claude-sonnet-4-20250514"
        let sessionId = "session-cross-file"

        let parentOverlap: [String: Any] = [
            "type": "assistant",
            "timestamp": iso0,
            "sessionId": sessionId,
            "requestId": "req_overlap",
            "isSidechain": false,
            "message": [
                "id": "msg_overlap",
                "model": model,
                "usage": [
                    "input_tokens": 100,
                    "cache_creation_input_tokens": 20,
                    "cache_read_input_tokens": 10,
                    "output_tokens": 30,
                ],
            ],
        ]
        let compactOverlap: [String: Any] = [
            "type": "assistant",
            "timestamp": iso1,
            "sessionId": sessionId,
            "requestId": "req_overlap",
            "isSidechain": true,
            "message": [
                "id": "msg_overlap",
                "model": model,
                "usage": [
                    "input_tokens": 100,
                    "cache_creation_input_tokens": 20,
                    "cache_read_input_tokens": 10,
                    "output_tokens": 30,
                ],
            ],
        ]
        let nonCompactOverlap: [String: Any] = [
            "type": "assistant",
            "timestamp": iso2,
            "sessionId": sessionId,
            "requestId": "req_overlap",
            "isSidechain": true,
            "message": [
                "id": "msg_overlap",
                "model": model,
                "usage": [
                    "input_tokens": 100,
                    "cache_creation_input_tokens": 20,
                    "cache_read_input_tokens": 10,
                    "output_tokens": 30,
                ],
            ],
        ]
        let uniqueSidechain: [String: Any] = [
            "type": "assistant",
            "timestamp": iso3,
            "sessionId": sessionId,
            "requestId": "req_unique_sidechain",
            "isSidechain": true,
            "message": [
                "id": "msg_unique_sidechain",
                "model": model,
                "usage": [
                    "input_tokens": 70,
                    "cache_creation_input_tokens": 5,
                    "cache_read_input_tokens": 0,
                    "output_tokens": 20,
                ],
            ],
        ]

        _ = try env.writeClaudeProjectFile(
            relativePath: "project-a/\(sessionId).jsonl",
            contents: env.jsonl([parentOverlap]))
        _ = try env.writeClaudeProjectFile(
            relativePath: "project-a/\(sessionId)/subagents/agent-acompact-overlap.jsonl",
            contents: env.jsonl([compactOverlap]))
        _ = try env.writeClaudeProjectFile(
            relativePath: "project-a/\(sessionId)/subagents/agent-aside_question-overlap.jsonl",
            contents: env.jsonl([nonCompactOverlap, uniqueSidechain]))

        var options = CostUsageScanner.Options(
            codexSessionsRoot: nil,
            claudeProjectsRoots: [env.claudeProjectsRoot],
            cacheRoot: env.cacheRoot)
        options.refreshMinIntervalSeconds = 0

        let report = CostUsageScanner.loadDailyReport(
            provider: .claude,
            since: day,
            until: day,
            now: day,
            options: options)

        #expect(report.data.count == 1)
        #expect(report.data[0].inputTokens == 170)
        #expect(report.data[0].cacheCreationTokens == 25)
        #expect(report.data[0].cacheReadTokens == 10)
        #expect(report.data[0].outputTokens == 50)
        #expect(report.data[0].totalTokens == 255)
    }

    @Test
    func `claude forked transcript history dedups globally while new fork rows count`() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }

        let day = try env.makeLocalNoon(year: 2025, month: 12, day: 22)
        let iso0 = env.isoString(for: day)
        let iso1 = env.isoString(for: day.addingTimeInterval(1))
        let iso2 = env.isoString(for: day.addingTimeInterval(2))
        let model = "claude-sonnet-4-20250514"

        let copiedHistoryInOriginal: [String: Any] = [
            "type": "assistant",
            "timestamp": iso0,
            "sessionId": "session-original",
            "requestId": "req_copied_history",
            "isSidechain": false,
            "uuid": "assistant-uuid-copied",
            "parentUuid": "parent-uuid-copied",
            "message": [
                "id": "msg_copied_history",
                "model": model,
                "usage": [
                    "input_tokens": 100,
                    "cache_creation_input_tokens": 20,
                    "cache_read_input_tokens": 10,
                    "output_tokens": 30,
                ],
            ],
        ]
        var copiedHistoryInFork = copiedHistoryInOriginal
        copiedHistoryInFork["sessionId"] = "session-fork"

        let originalContinuation: [String: Any] = [
            "type": "assistant",
            "timestamp": iso1,
            "sessionId": "session-original",
            "requestId": "req_original_new",
            "isSidechain": false,
            "message": [
                "id": "msg_original_new",
                "model": model,
                "usage": [
                    "input_tokens": 40,
                    "cache_creation_input_tokens": 0,
                    "cache_read_input_tokens": 0,
                    "output_tokens": 10,
                ],
            ],
        ]
        let forkContinuation: [String: Any] = [
            "type": "assistant",
            "timestamp": iso2,
            "sessionId": "session-fork",
            "requestId": "req_fork_new",
            "isSidechain": false,
            "message": [
                "id": "msg_fork_new",
                "model": model,
                "usage": [
                    "input_tokens": 70,
                    "cache_creation_input_tokens": 5,
                    "cache_read_input_tokens": 0,
                    "output_tokens": 20,
                ],
            ],
        ]

        _ = try env.writeClaudeProjectFile(
            relativePath: "project-a/session-original.jsonl",
            contents: env.jsonl([copiedHistoryInOriginal, originalContinuation]))
        _ = try env.writeClaudeProjectFile(
            relativePath: "project-a/session-fork.jsonl",
            contents: env.jsonl([copiedHistoryInFork, forkContinuation]))

        var options = CostUsageScanner.Options(
            codexSessionsRoot: nil,
            claudeProjectsRoots: [env.claudeProjectsRoot],
            cacheRoot: env.cacheRoot)
        options.refreshMinIntervalSeconds = 0

        let report = CostUsageScanner.loadDailyReport(
            provider: .claude,
            since: day,
            until: day,
            now: day,
            options: options)

        #expect(report.data.count == 1)
        #expect(report.data[0].inputTokens == 210)
        #expect(report.data[0].cacheCreationTokens == 25)
        #expect(report.data[0].cacheReadTokens == 10)
        #expect(report.data[0].outputTokens == 60)
        #expect(report.data[0].totalTokens == 305)
        let cached = CostUsageScanner.loadDailyReport(
            provider: .claude, since: day, until: day, now: day, options: options)
        #expect(cached.data[0].inputTokens == 210)

    }

    @Test
    func `claude cross file dedup uses stable path order for same rank sidechains`() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }

        let day = try env.makeLocalNoon(year: 2025, month: 12, day: 23)
        let iso0 = env.isoString(for: day)
        let iso1 = env.isoString(for: day.addingTimeInterval(1))

        let model = "claude-sonnet-4-20250514"
        let sessionId = "session-sidechain-path-order"

        let firstSidechain: [String: Any] = [
            "type": "assistant",
            "timestamp": iso0,
            "sessionId": sessionId,
            "requestId": "req_path_order",
            "isSidechain": true,
            "message": [
                "id": "msg_path_order",
                "model": model,
                "usage": [
                    "input_tokens": 10,
                    "cache_creation_input_tokens": 0,
                    "cache_read_input_tokens": 0,
                    "output_tokens": 1,
                ],
            ],
        ]
        let secondSidechain: [String: Any] = [
            "type": "assistant",
            "timestamp": iso1,
            "sessionId": sessionId,
            "requestId": "req_path_order",
            "isSidechain": true,
            "message": [
                "id": "msg_path_order",
                "model": model,
                "usage": [
                    "input_tokens": 999,
                    "cache_creation_input_tokens": 0,
                    "cache_read_input_tokens": 0,
                    "output_tokens": 999,
                ],
            ],
        ]

        _ = try env.writeClaudeProjectFile(
            relativePath: "project-a/\(sessionId)/subagents/agent-a-first.jsonl",
            contents: env.jsonl([firstSidechain]))
        _ = try env.writeClaudeProjectFile(
            relativePath: "project-a/\(sessionId)/subagents/agent-b-second.jsonl",
            contents: env.jsonl([secondSidechain]))

        var options = CostUsageScanner.Options(
            codexSessionsRoot: nil,
            claudeProjectsRoots: [env.claudeProjectsRoot],
            cacheRoot: env.cacheRoot)
        options.refreshMinIntervalSeconds = 0

        let report = CostUsageScanner.loadDailyReport(
            provider: .claude,
            since: day,
            until: day,
            now: day,
            options: options)

        #expect(report.data.count == 1)
        #expect(report.data[0].inputTokens == 10)
        #expect(report.data[0].outputTokens == 1)
        #expect(report.data[0].totalTokens == 11)
    }

    @Test
    func `claude cross file dedup uses provider ids when session id is missing`() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }

        let day = try env.makeLocalNoon(year: 2025, month: 12, day: 23)
        let iso0 = env.isoString(for: day)
        let iso1 = env.isoString(for: day.addingTimeInterval(1))

        let model = "claude-sonnet-4-20250514"

        let missingSession: [String: Any] = [
            "type": "assistant",
            "timestamp": iso0,
            "requestId": "req_shared",
            "isSidechain": false,
            "message": [
                "id": "msg_shared",
                "model": model,
                "usage": [
                    "input_tokens": 10,
                    "cache_creation_input_tokens": 0,
                    "cache_read_input_tokens": 0,
                    "output_tokens": 1,
                ],
            ],
        ]
        let sessionScoped: [String: Any] = [
            "type": "assistant",
            "timestamp": iso1,
            "sessionId": "session-has-id",
            "requestId": "req_shared",
            "isSidechain": true,
            "message": [
                "id": "msg_shared",
                "model": model,
                "usage": [
                    "input_tokens": 20,
                    "cache_creation_input_tokens": 0,
                    "cache_read_input_tokens": 0,
                    "output_tokens": 2,
                ],
            ],
        ]

        _ = try env.writeClaudeProjectFile(
            relativePath: "project-a/missing-session-parent.jsonl",
            contents: env.jsonl([missingSession]))
        _ = try env.writeClaudeProjectFile(
            relativePath: "project-a/session-has-id/subagents/agent-a-sidechain.jsonl",
            contents: env.jsonl([sessionScoped]))

        var options = CostUsageScanner.Options(
            codexSessionsRoot: nil,
            claudeProjectsRoots: [env.claudeProjectsRoot],
            cacheRoot: env.cacheRoot)
        options.refreshMinIntervalSeconds = 0

        let report = CostUsageScanner.loadDailyReport(
            provider: .claude,
            since: day,
            until: day,
            now: day,
            options: options)

        #expect(report.data.count == 1)
        #expect(report.data[0].inputTokens == 10)
        #expect(report.data[0].outputTokens == 1)
        #expect(report.data[0].totalTokens == 11)
    }

    @Test
    func `claude rescans sessions when a new parent file overlaps cached sidechain data`() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }

        let day = try env.makeLocalNoon(year: 2025, month: 12, day: 24)
        let iso0 = env.isoString(for: day)
        let iso1 = env.isoString(for: day.addingTimeInterval(1))

        let model = "claude-sonnet-4-20250514"
        let sessionId = "session-cache-recompute"

        let sidechainOverlap: [String: Any] = [
            "type": "assistant",
            "timestamp": iso0,
            "sessionId": sessionId,
            "requestId": "req_overlap",
            "isSidechain": true,
            "message": [
                "id": "msg_overlap",
                "model": model,
                "usage": [
                    "input_tokens": 40,
                    "cache_creation_input_tokens": 0,
                    "cache_read_input_tokens": 0,
                    "output_tokens": 10,
                ],
            ],
        ]
        let uniqueSidechain: [String: Any] = [
            "type": "assistant",
            "timestamp": iso1,
            "sessionId": sessionId,
            "requestId": "req_unique",
            "isSidechain": true,
            "message": [
                "id": "msg_unique",
                "model": model,
                "usage": [
                    "input_tokens": 5,
                    "cache_creation_input_tokens": 0,
                    "cache_read_input_tokens": 0,
                    "output_tokens": 1,
                ],
            ],
        ]

        _ = try env.writeClaudeProjectFile(
            relativePath: "project-a/\(sessionId)/subagents/agent-acompact-cached.jsonl",
            contents: env.jsonl([sidechainOverlap, uniqueSidechain]))

        var options = CostUsageScanner.Options(
            codexSessionsRoot: nil,
            claudeProjectsRoots: [env.claudeProjectsRoot],
            cacheRoot: env.cacheRoot)
        options.refreshMinIntervalSeconds = 0

        let firstReport = CostUsageScanner.loadDailyReport(
            provider: .claude,
            since: day,
            until: day,
            now: day,
            options: options)

        #expect(firstReport.data.count == 1)
        #expect(firstReport.data[0].inputTokens == 45)
        #expect(firstReport.data[0].outputTokens == 11)
        #expect(firstReport.data[0].totalTokens == 56)

        let parentOverlap: [String: Any] = [
            "type": "assistant",
            "timestamp": iso0,
            "sessionId": sessionId,
            "requestId": "req_overlap",
            "isSidechain": false,
            "message": [
                "id": "msg_overlap",
                "model": model,
                "usage": [
                    "input_tokens": 40,
                    "cache_creation_input_tokens": 0,
                    "cache_read_input_tokens": 0,
                    "output_tokens": 10,
                ],
            ],
        ]

        _ = try env.writeClaudeProjectFile(
            relativePath: "project-a/\(sessionId).jsonl",
            contents: env.jsonl([parentOverlap]))

        let secondReport = CostUsageScanner.loadDailyReport(
            provider: .claude,
            since: day,
            until: day,
            now: day.addingTimeInterval(10),
            options: options)

        #expect(secondReport.data.count == 1)
        #expect(secondReport.data[0].inputTokens == 45)
        #expect(secondReport.data[0].outputTokens == 11)
        #expect(secondReport.data[0].totalTokens == 56)
    }

    @Test
    func `claude sonnet 4 6 pricing is available for base and dated models`() {
        let baseCost = CostUsagePricing.claudeCostUSD(
            model: "claude-sonnet-4-6",
            inputTokens: 1000,
            cacheReadInputTokens: 100,
            cacheCreationInputTokens: 50,
            outputTokens: 25)
        let datedCost = CostUsagePricing.claudeCostUSD(
            model: "claude-sonnet-4-6-20260219",
            inputTokens: 1000,
            cacheReadInputTokens: 100,
            cacheCreationInputTokens: 50,
            outputTokens: 25)

        #expect(baseCost != nil)
        #expect(datedCost != nil)
        #expect(baseCost == datedCost)
    }
}
