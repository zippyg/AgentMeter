import Foundation
import Testing
@testable import CodexBarCore

final class TranscriptReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var byteCount: Int64 = 0
    private var launchCount = 0

    var bytes: Int64 { self.lock.withLock { self.byteCount } }
    var launches: Int { self.lock.withLock { self.launchCount } }

    func record(_ event: CostUsageLogFile.ReadEvent) {
        self.lock.withLock {
            switch event {
            case let .bytes(count): self.byteCount += Int64(count)
            case .zstdLaunch: self.launchCount += 1
            }
        }
    }
}

struct CostUsageResumeTests {
    @Test
    func repricingBatchesPreserveRequestSizeAndPriorityModel() throws {
        let day = "2026-05-10"
        let range = CostUsageScanner.CostUsageDayRange(sinceKey: day, untilKey: day)
        let rows: [CostUsageScanner.CodexUsageRow] = [
            .init(day: day, model: "gpt-5.5", turnID: nil, input: 300_000, cached: 100_000, output: 741),
            .init(day: day, model: "gpt-5.5", turnID: "priority", input: 123_123, cached: 37_001, output: 23),
        ]
        let priorityTurns: [String: CostUsageScanner.CodexPriorityTurnMetadata] = [
            "priority": .init(turnID: "priority", model: "gpt-5.4"),
        ]
        let catalog = ModelsDevCatalog(providers: [:])
        let batch = CostUsageScanner.CodexPricingBatch(rows: rows, priorityTurns: priorityTurns)
        let decoded = try JSONDecoder().decode(
            CostUsageScanner.CodexPricingBatch.self, from: JSONEncoder().encode(batch))
        var cached = CostUsageScanner.makeFileUsage(mtimeUnixMs: 0, size: 0, days: [:], parsedBytes: nil)
        CostUsageScanner.repriceCodexFile(&cached, batches: [decoded], catalog: catalog)
        let expected = CostUsageScanner.codexModeSplitMaps(
            rows: rows, range: range, priorityTurns: priorityTurns, modelsDevCatalog: catalog, modelsDevCacheRoot: nil)

        #expect(cached.codexStandardCostNanos == expected.standardCostNanos)
        #expect(cached.codexPriorityCostNanos == expected.priorityCostNanos)
        #expect(cached.codexCostNanos == CostUsageScanner.codexCostNanos(
            rows: rows, range: range, modelsDevCatalog: catalog, modelsDevCacheRoot: nil))
        #expect(cached.codexPrioritySurchargeNanos == CostUsageScanner.codexPrioritySurchargeNanos(
            rows: rows, range: range, priorityTurns: priorityTurns, modelsDevCatalog: catalog, modelsDevCacheRoot: nil))
    }

    @Test
    func idleCodexReportTracksLinkedTranscripts() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }
        let day = try env.makeLocalNoon(year: 2026, month: 5, day: 10)
        let timestamp = env.isoString(for: day)
        let link = try env.writeCodexSessionFile(day: day, filename: "linked.jsonl", contents: "")
        let target = env.root.appendingPathComponent("linked-target")
        try FileManager.default.moveItem(at: link, to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        func write(_ tokens: Int) throws {
            try """
            {"type":"session_meta","payload":{"id":"linked-session"}}
            {"type":"turn_context","payload":{"model":"gpt-5.5"}}
            {"type":"event_msg","timestamp":"\(timestamp)","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\(tokens),"output_tokens":0}}}}

            """.write(to: target, atomically: true, encoding: .utf8)
        }
        let options = CostUsageScanner.Options(
            codexSessionsRoot: env.codexSessionsRoot, cacheRoot: env.cacheRoot,
            codexTraceDatabaseURL: env.root.appendingPathComponent("missing.sqlite"))
        try write(10)
        let first = CostUsageScanner.loadDailyReport(
            provider: .codex, since: day, until: day, now: day, options: options)
        #expect(first.summary?.totalTokens == 10)

        try write(50)
        let refreshed = CostUsageScanner.loadDailyReport(
            provider: .codex, since: day, until: day, now: day.addingTimeInterval(301), options: options)
        #expect(refreshed.summary?.totalTokens == 50)
    }

    @Test(arguments: [UsageProvider.codex, .claude])
    func interruptedBackfillResumesFromCheckpoint(provider: UsageProvider) throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }
        let day = try env.makeLocalNoon(year: 2026, month: 5, day: 10)
        let timestamp = env.isoString(for: day)
        func writeTranscript(_ index: Int) throws {
            if provider == .codex {
                _ = try env.writeCodexSessionFile(day: day, filename: "\(index).jsonl", contents: """
                    {"type":"session_meta","payload":{"id":"session-\(index)"}}
                    {"type":"turn_context","payload":{"model":"gpt-5.5"}}
                    {"type":"event_msg","timestamp":"\(timestamp)","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":10,"output_tokens":2}}}}

                    """)
            } else {
                _ = try env.writeClaudeProjectFile(relativePath: "project/\(index).jsonl", contents: """
                    {"type":"assistant","timestamp":"\(timestamp)","sessionId":"session-\(index)","message":{"model":"claude-sonnet-4-6","id":"msg-\(index)","usage":{"input_tokens":10,"output_tokens":2}}}

                    """)
            }
        }
        for index in 0..<251 { try writeTranscript(index) }
        var options = CostUsageScanner.Options(
            codexSessionsRoot: env.codexSessionsRoot,
            claudeProjectsRoots: [env.claudeProjectsRoot],
            cacheRoot: env.cacheRoot,
            codexTraceDatabaseURL: env.root.appendingPathComponent("missing.sqlite"))
        let complete = CostUsageCacheIO.cacheFileURL(provider: provider, cacheRoot: env.cacheRoot)
        let checkpoint = complete.deletingPathExtension().appendingPathExtension("checkpoint.\(complete.pathExtension)")
        #expect(throws: CancellationError.self) {
            try CostUsageScanner.loadDailyReportCancellable(
                provider: provider, since: day, until: day, now: day, options: options,
                checkCancellation: {
                    if FileManager.default.fileExists(atPath: checkpoint.path) { throw CancellationError() }
                })
        }
        #expect(!FileManager.default.fileExists(atPath: complete.path))
        let (partial, resuming, _) = CostUsageCacheIO.loadForScan(
            provider: provider, cacheRoot: env.cacheRoot, useResidentCache: false)
        #expect(resuming)
        #expect(partial.files.count == 250)

        let nextDay = try #require(Calendar.current.date(byAdding: .day, value: 1, to: day))
        let range = CostUsageScanner.CostUsageDayRange(since: day, until: nextDay)
        let covered = partial.files.values.filter {
            let window = provider == .codex ? $0.codexScanWindow : $0.claudeScanWindow
            return window?.covers(range) == true
        }.count
        #expect(covered == 250)
        let io = TranscriptReadCounter()
        let resumed = CostUsageLogFile.$observeRead.withValue(io.record) {
            CostUsageScanner.loadDailyReport(
                provider: provider, since: day, until: nextDay, now: nextDay, options: options)
        }
        #expect(resumed.summary?.totalTokens == 251 * 12)
        #expect(io.bytes > 0 && io.bytes < 2_000, "Resume read \(io.bytes) transcript bytes")
        #expect(!FileManager.default.fileExists(atPath: checkpoint.path))

        options.cacheRoot = env.root.appendingPathComponent("clean-cache")
        let cold = CostUsageScanner.loadDailyReport(
            provider: provider, since: day, until: nextDay, now: nextDay, options: options)
        #expect(resumed.data == cold.data)
        #expect(resumed.summary == cold.summary)

        let cache = CostUsageCacheIO.cacheFileURL(provider: provider, cacheRoot: options.cacheRoot)
        let generation = CostUsageScanner.codexFileMetadata(fileURL: cache).fileId
        let idle = CostUsageScanner.loadDailyReport(
            provider: provider, since: day, until: nextDay, now: nextDay.addingTimeInterval(301), options: options)
        #expect(idle.data == cold.data)
        #expect(CostUsageScanner.codexFileMetadata(fileURL: cache).fileId == generation)

        try writeTranscript(251)
        let early = CostUsageScanner.loadDailyReport(
            provider: provider, since: day, until: nextDay, now: nextDay.addingTimeInterval(20), options: options)
        #expect(early.data == cold.data)
        let active = CostUsageScanner.loadDailyReport(
            provider: provider, since: day, until: nextDay, now: nextDay.addingTimeInterval(302), options: options)
        #expect(active.summary?.totalTokens == 252 * 12)
    }
}
