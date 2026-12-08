import Foundation
import Testing
@testable import CodexBarCore
#if canImport(Darwin)
import Darwin
#endif

struct CostUsageCacheTests {
    @Test
    func `cache file URL uses provider artifact versions`() {
        let root = URL(fileURLWithPath: "/tmp/codexbar-cost-cache", isDirectory: true)

        let codexURL = CostUsageCacheIO.cacheFileURL(provider: .codex, cacheRoot: root)
        let claudeURL = CostUsageCacheIO.cacheFileURL(provider: .claude, cacheRoot: root)
        let vertexURL = CostUsageCacheIO.cacheFileURL(provider: .vertexai, cacheRoot: root)

        #expect(codexURL.lastPathComponent == "codex-v12.json")
        #expect(claudeURL.lastPathComponent == "claude-v10.json.lzfse")
        #expect(vertexURL.lastPathComponent == "vertexai-v10.json.lzfse")
    }

    @Test
    func periodicCacheAppliesEditsAndKeepsTheSnapshot() throws {
        let root = try self.makeTemporaryCacheRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let url = CostUsageCacheIO.cacheFileURL(provider: .claude, cacheRoot: root)
        var cache = CostUsageCache()
        cache.lastScanUnixMs = 1
        cache.files["removed"] = .init(mtimeUnixMs: 10, size: 20, days: [:], claudeRows: .init([]))
        cache.files["kept"] = .init(
            mtimeUnixMs: 11, size: 21, days: [:],
            fileIdentity: (0..<1024).map { _ in UUID().uuidString }.joined(), claudeRows: .init([]))
        #expect(CostUsageCacheIO.save(provider: .claude, cache: cache, cacheRoot: root))
        let previous = CostUsageCacheIO.revision(for: url)

        cache.lastScanUnixMs = 2
        cache.files.removeValue(forKey: "removed")
        cache.files["added"] = .init(mtimeUnixMs: 12, size: 22, days: [:], claudeRows: .init([]))
        let saved = try #require(CostUsageCacheIO.finishScan(
            provider: .claude, cache: cache, cacheRoot: root, changedPaths: ["removed", "added"],
            previous: previous))
        #expect(saved.snapshot == previous.snapshot)
        #expect(saved != previous)
        let reloaded = try CostUsageCacheIO.read(at: url)
        #expect(Set(reloaded.files.keys) == ["kept", "added"])
        #expect(reloaded.lastScanUnixMs == 2)
        #expect(CostUsageCacheIO.finishScan(
            provider: .claude, cache: CostUsageCache(), cacheRoot: root, changedPaths: [],
            previous: previous) == nil)

        cache.files["added"]?.fileIdentity = String(repeating: "x", count: Int(saved.snapshot.size) + 1)
        let compacted = try #require(CostUsageCacheIO.finishScan(
            provider: .claude, cache: cache, cacheRoot: root, changedPaths: ["added"], previous: saved))
        #expect(compacted.snapshot != saved.snapshot)
        #expect(!FileManager.default.fileExists(atPath: saved.overlay.path))
        let folded = try CostUsageCacheIO.read(at: url)
        #expect(Set(folded.files.keys) == ["kept", "added"])
        #expect(folded.files["added"]?.fileIdentity == cache.files["added"]?.fileIdentity)
    }

    @Test
    func agedSnapshotFoldsOverlayAndRemovesJournal() throws {
        let root = try self.makeTemporaryCacheRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let url = CostUsageCacheIO.cacheFileURL(provider: .codex, cacheRoot: root)
        var cache = CostUsageCache(lastScanUnixMs: 1)
        cache.days["2026-05-18"] = ["gpt-5.5": [1, 2, 3]]
        cache.files["kept"] = .init(
            mtimeUnixMs: 1, size: 1, days: [:], fileIdentity: String(repeating: "x", count: 32_768))
        try #require(CostUsageCacheIO.save(provider: .codex, cache: cache, cacheRoot: root))
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-8 * 24 * 60 * 60)],
                             ofItemAtPath: url.path)
        let previous = CostUsageCacheIO.revision(for: url)
        let overlay = URL(fileURLWithPath: previous.overlay.path)
        let journal = overlay.path + "-journal"
        cache.lastScanUnixMs = 2
        try CostUsageCacheOverlay.write(
            url: overlay, snapshot: try #require(previous.snapshot.snapshotID), cache: cache, paths: [],
            checkRevision: { true })
        try Data().write(to: URL(fileURLWithPath: journal))
        let withOverlay = CostUsageCacheIO.revision(for: url)
        try #require(withOverlay.overlay.size <= withOverlay.snapshot.size)
        let loaded = try CostUsageCacheIO.read(at: url)
        let folded = try #require(CostUsageCacheIO.finishScan(
            provider: .codex, cache: loaded, cacheRoot: root, changedPaths: [],
            previous: withOverlay, skipWrite: true))
        #expect(folded.snapshot != previous.snapshot)
        #expect(!fm.fileExists(atPath: overlay.path))
        #expect(!fm.fileExists(atPath: journal))
        let rolledBack = try JSONDecoder().decode(CostUsageCache.self, from: Data(contentsOf: url))
        #expect(rolledBack.producerKey == "codex:cu:pabb13d25fe728805")
        #expect(rolledBack.days == cache.days)
        #expect(rolledBack.lastScanUnixMs == 2)
    }

    @Test
    func firstLoadRemovesOnlyOrphanedOverlays() throws {
        let root = try self.makeTemporaryCacheRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = CostUsageCacheIO.cacheFileURL(provider: .claude, cacheRoot: root)
        var cache = CostUsageCache(lastScanUnixMs: 1)
        try #require(CostUsageCacheIO.save(provider: .claude, cache: cache, cacheRoot: root))
        let revision = CostUsageCacheIO.revision(for: url)
        let overlay = URL(fileURLWithPath: revision.overlay.path)
        cache.lastScanUnixMs = 2
        try CostUsageCacheOverlay.write(
            url: overlay, snapshot: try #require(revision.snapshot.snapshotID), cache: cache, paths: [],
            checkRevision: { true })
        let orphan = url.appendingPathExtension("0:0:0:0:0.sqlite")
        let unrelated = url.deletingLastPathComponent().appendingPathComponent("other.sqlite")
        let orphanJournal = URL(fileURLWithPath: orphan.path + "-journal")
        for file in [orphan, orphanJournal, unrelated] { try Data().write(to: file) }

        #expect(CostUsageCacheIO.load(provider: .claude, cacheRoot: root).lastScanUnixMs == 2)
        #expect(FileManager.default.fileExists(atPath: overlay.path))
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        #expect(!FileManager.default.fileExists(atPath: orphanJournal.path))
    }

    @Test
    func `cache load requires matching producer key`() throws {
        let root = try self.makeTemporaryCacheRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        var cache = CostUsageCache()
        cache.lastScanUnixMs = 123
        cache.days = ["2026-05-18": ["gpt-5.5": [1, 2, 3]]]

        CostUsageCacheIO.save(
            provider: .codex,
            cache: cache,
            cacheRoot: root,
            producerKey: "codex:cu:p1111111111111111")

        let loaded = CostUsageCacheIO.load(
            provider: .codex,
            cacheRoot: root,
            producerKey: "codex:cu:p1111111111111111")
        #expect(loaded.producerKey == "codex:cu:p1111111111111111")
        #expect(loaded.lastScanUnixMs == 123)
        #expect(loaded.days["2026-05-18"]?["gpt-5.5"] == [1, 2, 3])

        let stale = CostUsageCacheIO.load(
            provider: .codex,
            cacheRoot: root,
            producerKey: "codex:cu:p2222222222222222")
        #expect(stale.lastScanUnixMs == 0)
        #expect(stale.files.isEmpty)
        #expect(stale.days.isEmpty)
    }

    @Test
    func `legacy cache without producer key is ignored`() throws {
        let root = try self.makeTemporaryCacheRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let url = CostUsageCacheIO.cacheFileURL(provider: .codex, cacheRoot: root)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        let legacy = """
        {
          "version": 1,
          "lastScanUnixMs": 999,
          "files": {},
          "days": {
            "2026-05-18": {
              "gpt-5": [1, 0, 0]
            }
          }
        }
        """
        try legacy.write(to: url, atomically: false, encoding: .utf8)

        let loaded = CostUsageCacheIO.load(
            provider: .codex,
            cacheRoot: root,
            producerKey: "codex:cu:p1111111111111111")

        #expect(loaded.lastScanUnixMs == 0)
        #expect(loaded.days.isEmpty)
    }

    @Test(arguments: ["codex:cu:p3c27f997569eb3c5", "codex:cu:pabb13d25fe728805"])
    func `current codex cache accepts compatible producers`(producer: String) throws {
        let root = try self.makeTemporaryCacheRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        var cache = CostUsageCache()
        cache.lastScanUnixMs = 123
        cache.days = ["2026-05-18": ["gpt-5.5": [1, 2, 3]]]
        CostUsageCacheIO.save(
            provider: .codex,
            cache: cache,
            cacheRoot: root,
            producerKey: producer)

        let loaded = CostUsageCacheIO.load(provider: .codex, cacheRoot: root)

        #expect(loaded.lastScanUnixMs == 123)
        #expect(loaded.days["2026-05-18"]?["gpt-5.5"] == [1, 2, 3])
    }

    @Test
    func `non codex cache does not require producer key`() throws {
        let root = try self.makeTemporaryCacheRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let url = CostUsageCacheIO.legacyCacheFileURL(provider: .claude, cacheRoot: root)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        let legacy = """
        {
          "version": 1,
          "lastScanUnixMs": 999,
          "files": {},
          "days": {
            "2026-05-18": {
              "claude-sonnet-4-5": [1, 0, 0]
            }
          }
        }
        """
        try legacy.write(to: url, atomically: false, encoding: .utf8)

        let loaded = CostUsageCacheIO.load(provider: .claude, cacheRoot: root)

        #expect(loaded.lastScanUnixMs == 999)
        #expect(loaded.days["2026-05-18"]?["claude-sonnet-4-5"] == [1, 0, 0])
    }

    @Test
    func `legacy cache migrates quoted paths and stays readable after a save`() throws {
        let root = try self.makeTemporaryCacheRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = CostUsageCacheIO.legacyCacheFileURL(provider: .claude, cacheRoot: root)
        let path = #"folder/"quoted", {file}\name.jsonl"#
        var cache = CostUsageCache()
        cache.files[path] = .init(mtimeUnixMs: 12, size: 34, days: [:], parsedBytes: 34)
        cache.roots = ["folder": 12]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(cache).write(to: url)

        var streamed = CostUsageCacheIO.load(provider: .claude, cacheRoot: root)
        #expect(streamed.files[path]?.parsedBytes == 34)
        #expect(streamed.roots == cache.roots)
        streamed.lastScanUnixMs = 123
        let stale = url.deletingLastPathComponent().appendingPathComponent(".tmp-stale.json")
        let recent = url.deletingLastPathComponent().appendingPathComponent(".tmp-recent.json")
        try Data().write(to: stale)
        try Data().write(to: recent)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: stale.path)
        CostUsageCacheIO.save(provider: .claude, cache: streamed, cacheRoot: root)
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(FileManager.default.fileExists(atPath: recent.path))
        let legacy = try JSONDecoder().decode(CostUsageCache.self, from: Data(contentsOf: url))
        #expect(legacy.files[path]?.parsedBytes == 34)
        #expect(legacy.lastScanUnixMs == 0)
        let decoded = CostUsageCacheIO.load(provider: .claude, cacheRoot: root)
        #expect(decoded.files[path]?.size == 34)
        #expect(decoded.roots == cache.roots)
        #expect(decoded.lastScanUnixMs == 123)
    }

    @Test
    func migratesFreshLegacyCacheWithoutRescanning() throws {
        let root = try self.makeTemporaryCacheRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1_796_659_200)
        let range = CostUsageScanner.CostUsageDayRange(since: now, until: now)
        var cache = CostUsageCache()
        cache.scanSinceKey = range.scanSinceKey
        cache.scanUntilKey = range.scanUntilKey
        cache.lastScanUnixMs = Int64(now.timeIntervalSince1970 * 1000)
        cache.days = [range.sinceKey: ["claude-sonnet-4-5": [12, 0, 0, 1]]]

        let legacy = CostUsageCacheIO.legacyCacheFileURL(provider: .claude, cacheRoot: root)
        #expect(legacy.lastPathComponent == "claude-v7.json")
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = try JSONEncoder().encode(cache)
        try original.write(to: legacy)
        let rollbackCache = legacy.deletingLastPathComponent().appendingPathComponent("claude-v8.json.lzfse")
        let rollbackBytes = Data("previous build's cache".utf8)
        try rollbackBytes.write(to: rollbackCache)
        let options = CostUsageScanner.Options(claudeProjectsRoots: [], cacheRoot: root)
        let report = CostUsageScanner.loadDailyReport(
            provider: .claude, since: now, until: now, now: now, options: options)
        #expect(report.summary?.totalInputTokens == 12)
        #expect(try Data(contentsOf: legacy) == original)
        #expect(try Data(contentsOf: rollbackCache) == rollbackBytes)
        let compact = CostUsageCacheIO.cacheFileURL(provider: .claude, cacheRoot: root)
        #expect(FileManager.default.fileExists(atPath: compact.path))
    }

    @Test
    func claudeCacheRejectsTruncatedIdentifierArena() throws {
        let root = try self.makeTemporaryCacheRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = CostUsageCacheIO.cacheFileURL(provider: .claude, cacheRoot: root)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var bytes = withUnsafeBytes(of: UInt64(128).littleEndian) { Data($0) }
        bytes.append(contentsOf: [65, 66, 67])
        try bytes.write(to: url)
        #expect(throws: (any Error).self) { try CostUsageCacheIO.read(at: url) }
        #expect(CostUsageCacheIO.load(provider: .claude, cacheRoot: root).files.isEmpty)
    }

    @Test
    func `streamed cache rejects missing delimiters after the files dictionary`() throws {
        let root = try self.makeTemporaryCacheRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = CostUsageCacheIO.legacyCacheFileURL(provider: .claude, cacheRoot: root)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"version":1,"files":{}"lastScanUnixMs":123,"days":{}}"#.utf8).write(to: url)
        #expect(CostUsageCacheIO.load(provider: .claude, cacheRoot: root).lastScanUnixMs == 0)
    }

    @Test
    func `current producer key uses generated parser hash for codex only`() {
        let codexKey = CostUsageCacheIO.currentProducerKey(
            provider: .codex,
            parserHash: "abc1234567890def")
        let standaloneKey = CostUsageCacheIO.currentProducerKey(
            provider: .claude,
            parserHash: "abc1234567890def")

        #expect(codexKey == "codex:cu:pabc1234567890def")
        #expect(standaloneKey == nil)
    }

    @Test
    func `generated parser hash is stable short lowercase hex`() {
        let hash = CodexParserHash.value

        #expect(hash.range(of: #"^[0-9a-f]{16}$"#, options: .regularExpression) != nil)
        #expect(CostUsageCacheIO.currentProducerKey(provider: .codex) == "codex:cu:pabb13d25fe728805")
    }

    private func makeTemporaryCacheRoot() throws -> URL {
        let root = CostUsageTestEnvironment.temporaryDirectory
            .appendingPathComponent("codexbar-cost-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}

#if canImport(Darwin)
struct CostUsageCacheMemoryTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTMETER_CACHE_MEMORY_TEST"] == "1"))
    func largeClaudeCachePeakFootprint() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = CostUsageCacheIO.legacyCacheFileURL(provider: .claude, cacheRoot: root)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fileCount = 256
        let rowsPerFile = 900
        let row = #"""
        {"dayKey":"2026-12-07","model":"claude-sonnet-4-5","sessionId":"1abc2345-1111-4000-8888-000000000000","requestId":"req_01aaaaaaaaaaaaaaaaaaaaaa","messageId":"msg_01bbbbbbbbbbbbbbbbbbbbbb","timestampUnixMs":1796659200000,"isSidechain":false,"pathRole":"parent","input":123,"cacheRead":456,"cacheCreate":0,"output":45,"costNanos":123456,"costPriced":true,"account":"slot:1"}
        """#
        // Build the fixture on disk one session at a time so its construction doesn't set the peak.
        try Data(#"{"version":1,"lastScanUnixMs":123,"days":{},"files":{"#.utf8).write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        let rows = Array(repeating: row, count: rowsPerFile).joined(separator: ",")
        for index in 0..<fileCount {
            let prefix = index == 0 ? "" : ","
            let entry = #"\#(prefix)"file-\#(index).jsonl":{"mtimeUnixMs":1,"size":123,"days":{},"claudeRows":[\#(rows)]}"#
            try handle.write(contentsOf: Data(entry.utf8))
        }
        try handle.write(contentsOf: Data("}}".utf8))
        try handle.close()
        let bytes = try #require(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let compact = CostUsageCacheIO.cacheFileURL(provider: .claude, cacheRoot: root)
        let before = try Self.peakFootprint()
        let legacy = ProcessInfo.processInfo.environment["AGENTMETER_CACHE_MEMORY_BASELINE"] == "1"
        let clock = ContinuousClock()
        let start = clock.now
        let (files, loadedRows) = try autoreleasepool {
            let loaded = try legacy ? CostUsageCacheIO.read(at: url)
                : CostUsageCacheIO.load(provider: .claude, cacheRoot: root)
            return (loaded.files.count, loaded.files["file-255.jsonl"]?.claudeRows?.count)
        }
        let firstLoad = start.duration(to: clock.now)
        #expect(files == fileCount)
        #expect(loadedRows == rowsPerFile)
        let peak = try Self.peakFootprint()
        let mib = 1024 * 1024
        if legacy {
            print("Legacy cache: \(bytes) bytes, streamed load \(firstLoad), peak +\((peak - before) / mib) MiB")
        } else {
            let compactSize = try #require(try compact.resourceValues(forKeys: [.fileSizeKey]).fileSize)
            #expect(compactSize < bytes / 10)
            let warmStart = clock.now
            let rowCount = try autoreleasepool {
                try CostUsageCacheIO.read(at: compact).files["file-255.jsonl"]?.claudeRows?.count
            }
            #expect(rowCount == rowsPerFile)
            print("Compact cache: \(compactSize) bytes, migration \(firstLoad), "
                + "warm load \(warmStart.duration(to: clock.now)), migration peak +\((peak - before) / mib) MiB")
            #expect(peak - before < 160 * mib)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTMETER_CACHE_MEMORY_SOURCE"] != nil))
    func measureExistingClaudeCache() throws {
        let source = try #require(ProcessInfo.processInfo.environment["AGENTMETER_CACHE_MEMORY_SOURCE"])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = CostUsageCacheIO.legacyCacheFileURL(provider: .claude, cacheRoot: root)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: source), to: url)
        let compact = CostUsageCacheIO.cacheFileURL(provider: .claude, cacheRoot: root)
        let legacyBytes = try #require(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let mode = ProcessInfo.processInfo.environment["AGENTMETER_CACHE_MEMORY_BASELINE"] == "1"
        let target = mode ? url : compact
        let clock = ContinuousClock()
        if !mode {
            let start = clock.now
            let count = autoreleasepool { CostUsageCacheIO.load(provider: .claude, cacheRoot: root).files.count }
            #expect(count > 0)
            print("Existing cache migration: \(start.duration(to: clock.now))")
        }
        CostUsageScanExecutor.releaseFreeMallocPages()
        let bytes = try #require(try target.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let start = clock.now
        let cpuStart = Darwin.clock()
        let files = try autoreleasepool { try CostUsageCacheIO.read(at: target).files.count }
        let cpuSeconds = Double(Darwin.clock() - cpuStart) / Double(CLOCKS_PER_SEC)
        let elapsed = start.duration(to: clock.now)
        CostUsageScanExecutor.releaseFreeMallocPages()
        let memory = try Self.vmInfo()
        #expect(files > 0)
        print("Existing \(mode ? "legacy" : "compact") cache: \(bytes) / \(legacyBytes) bytes, "
            + "load \(elapsed), CPU \(cpuSeconds) seconds, peak \(memory.ledger_phys_footprint_peak) bytes, "
            + "settled RSS \(memory.resident_size) bytes, footprint \(memory.phys_footprint) bytes")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTMETER_PROFILE_CLAUDE_SCAN"] != nil))
    func measureClaudeScanOnLocalCorpus() async throws {
        let environment = ProcessInfo.processInfo.environment
        let suppliedRoot = environment["AGENTMETER_PROFILE_CACHE_ROOT"].map { URL(fileURLWithPath: $0) }
        let root = suppliedRoot ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            if suppliedRoot == nil { try? FileManager.default.removeItem(at: root) }
        }
        let warm = environment["AGENTMETER_PROFILE_CLAUDE_SCAN"] == "warm"
        let compact = CostUsageCacheIO.cacheFileURL(provider: .claude, cacheRoot: root)
        let usingCompact = warm && FileManager.default.fileExists(atPath: compact.path)
        if warm, !usingCompact {
            let source = try #require(ProcessInfo.processInfo.environment["AGENTMETER_CACHE_MEMORY_SOURCE"])
            let url = CostUsageCacheIO.legacyCacheFileURL(provider: .claude, cacheRoot: root)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: URL(fileURLWithPath: source), to: url)
        }
        let now = Date()
        let since = try #require(Calendar.current.date(byAdding: .day, value: -29, to: now))
        let clock = ContinuousClock()
        let start = clock.now
        let cpuStart = Darwin.clock()
        let daily = try await CostUsageScanExecutor.run { check in
            var options = CostUsageScanner.Options(cacheRoot: root, claudeLogProviderFilter: .excludeVertexAI)
            options.refreshMinIntervalSeconds = 0
            return try CostUsageScanner.loadDailyReportCancellable(
                provider: .claude, since: since, until: now, now: now, options: options, checkCancellation: check)
        }
        let memory = try Self.vmInfo()
        let cpuSeconds = Double(Darwin.clock() - cpuStart) / Double(CLOCKS_PER_SEC)
        #expect(!daily.data.isEmpty)
        let mode = usingCompact ? "warm" : warm ? "with installed cache migration" : "cold"
        print("Claude corpus \(mode): "
            + "\(start.duration(to: clock.now)), CPU \(cpuSeconds) seconds, "
            + "peak \(memory.ledger_phys_footprint_peak) bytes, settled RSS \(memory.resident_size) bytes, "
            + "footprint \(memory.phys_footprint) bytes")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTMETER_PROFILE_PACKED_CACHE"] != nil))
    func measurePackedCacheStages() throws {
        let path = try #require(ProcessInfo.processInfo.environment["AGENTMETER_PROFILE_PACKED_CACHE"])
        let before = try Self.vmInfo()
        let now = Date()
        let since = try #require(Calendar.current.date(byAdding: .day, value: -29, to: now))
        let range = CostUsageScanner.CostUsageDayRange(since: since, until: now)
        let cache = try CostUsageCacheIO.read(at: URL(fileURLWithPath: path))
        let loaded = try Self.vmInfo()
        let count = cache.files.values.reduce(0) { $0 + ($1.claudeRows?.count ?? 0) }
        let daily = CostUsageScanner.buildClaudeReportFromCache(cache: cache, range: range)
        let reported = try Self.vmInfo()
        #expect(!daily.data.isEmpty)
        print("Claude packed cache stages (bytes, footprint/peak), \(count) rows: "
            + "before \(before.phys_footprint)/\(before.ledger_phys_footprint_peak), "
            + "loaded \(loaded.phys_footprint)/\(loaded.ledger_phys_footprint_peak), "
            + "reported \(reported.phys_footprint)/\(reported.ledger_phys_footprint_peak)")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTMETER_COMPARE_CLAUDE_CACHE"] != nil))
    func compareOldAndNewReconciliationOnLocalCorpus() throws {
        let path = try #require(ProcessInfo.processInfo.environment["AGENTMETER_COMPARE_CLAUDE_CACHE"])
        let cache = try CostUsageCacheIO.read(at: URL(fileURLWithPath: path))
        let now = Date()
        let since = try #require(Calendar.current.date(byAdding: .day, value: -29, to: now))
        let range = CostUsageScanner.CostUsageDayRange(since: since, until: now)
        let original = CostUsageScannerClaudeRegressionTests.legacyClaudeReport(cache: cache, range: range)
        let current = CostUsageScanner.buildClaudeReportFromCache(cache: cache, range: range)
        let sameSummary = original.summary == current.summary
        #expect(!original.data.isEmpty)
        #expect(sameSummary)

        // Check each selected row and traversal order exactly. The final account display sums
        // model costs in dictionary order, which can vary by a last floating-point bit.
        var expected: [CostUsageScanner.ClaudeUsageRow] = []
        CostUsageScannerClaudeRegressionTests.forEachLegacyReconciledClaudeRow(cache: cache) {
            expected.append($0)
        }
        var next = 0
        var sameRows = true
        CostUsageScanner.forEachReconciledClaudeRow(cache: cache) { row in
            sameRows = sameRows && next < expected.count && row == expected[next]
            next += 1
        }
        #expect(sameRows)
        #expect(next == expected.count)
        print("Claude corpus comparison: \(next) reconciled rows across \(current.data.count) days")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTMETER_PERIODIC_SOURCE"] != nil))
    func measurePeriodicClaudePass() async throws {
        let fm = FileManager.default
        let source = try #require(ProcessInfo.processInfo.environment["AGENTMETER_PERIODIC_SOURCE"])
        let root = CostUsageTestEnvironment.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let extra = root.appendingPathComponent("appends")
        try fm.createDirectory(at: extra, withIntermediateDirectories: true)
        let cache = CostUsageCacheIO.cacheFileURL(provider: .claude, cacheRoot: root)
        try fm.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: URL(fileURLWithPath: source), to: cache)
        let now = Date()
        let since = try #require(Calendar.current.date(byAdding: .day, value: -29, to: now))
        let timestamp = ISO8601DateFormatter().string(from: now)
        let files = try (0..<5).map { index in
            let file = extra.appendingPathComponent("periodic-\(index).jsonl")
            try Data().write(to: file)
            return file
        }
        let roots = CostUsageScanner.defaultClaudeProjectsRoots(options: .init()) + [extra]
        func scan(at time: Date) async throws -> CostUsageDailyReport {
            try await CostUsageScanExecutor.run { check in
                var options = CostUsageScanner.Options(
                    claudeProjectsRoots: roots, cacheRoot: root, claudeLogProviderFilter: .excludeVertexAI)
                options.refreshMinIntervalSeconds = 1
                return try CostUsageScanner.loadDailyReportCancellable(
                    provider: .claude, since: since, until: now, now: time, options: options, checkCancellation: check)
            }
        }
        let first = try await scan(at: now.addingTimeInterval(10))
        #expect(!first.data.isEmpty)
        let writer = Task.detached {
            for tick in 0..<Int.max {
                try Task.checkCancellation()
                for (index, file) in files.enumerated() {
                    let line = """
                    {"type":"assistant","timestamp":"\(timestamp)","sessionId":"periodic-\(index)","message":{"model":"claude-sonnet-4-6","id":"periodic-\(index)-\(tick)","usage":{"input_tokens":10,"output_tokens":2}}}

                    """
                    let handle = try FileHandle(forWritingTo: file)
                    try handle.seekToEnd()
                    try handle.write(contentsOf: Data(line.utf8))
                    try handle.close()
                }
                try await Task.sleep(for: .seconds(1))
            }
        }
        defer { writer.cancel() }
        for pass in 0..<5 {
            try await Task.sleep(for: .seconds(1))
            let start = Darwin.clock()
            _ = try await scan(at: now.addingTimeInterval(Double(13 + pass * 3)))
            let cpu = Double(Darwin.clock() - start) / Double(CLOCKS_PER_SEC)
            try await Task.sleep(for: .milliseconds(300))
            let memory = try Self.vmInfo()
            print("Periodic pass \(pass + 1): CPU \(cpu)s, footprint \(memory.phys_footprint) bytes, "
                + "RSS \(memory.resident_size) bytes")
        }
        writer.cancel()
        do {
            try await writer.value
        } catch is CancellationError {}
        let settledStart = Darwin.clock()
        let settled = try await scan(at: now.addingTimeInterval(40))
        let settledCPU = Double(Darwin.clock() - settledStart) / Double(CLOCKS_PER_SEC)
        try await Task.sleep(for: .milliseconds(300))
        let settledMemory = try Self.vmInfo()
        print("Pass after synthetic appends stopped: CPU \(settledCPU)s, footprint \(settledMemory.phys_footprint) bytes")
        let disk = try CostUsageCacheIO.read(at: cache)
        let range = CostUsageScanner.CostUsageDayRange(since: since, until: now)
        let rebuilt = CostUsageScanner.buildClaudeReportFromCache(cache: disk, range: range, modelsDevCacheRoot: root)
        try #require(settled.summary == rebuilt.summary)
        try #require(settled.data.map(\.date) == rebuilt.data.map(\.date))
        try #require(settled.data.map(\.totalTokens) == rebuilt.data.map(\.totalTokens))
        try #require(settled.data.map(\.costUSD) == rebuilt.data.map(\.costUSD))
        print("Periodic aggregate matches full cache reconciliation across \(rebuilt.data.count) days")
    }

    private static func peakFootprint() throws -> Int {
        let peak = try Self.vmInfo().ledger_phys_footprint_peak
        return try #require(peak > 0 ? Int(peak) : nil)
    }

    private static func vmInfo() throws -> task_vm_info_data_t {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        #expect(result == KERN_SUCCESS)
        return info
    }
}
#endif
