import Foundation
#if canImport(Compression)
import Compression
import Darwin
#endif

enum CostUsageCacheIO {
    private static let compatibleCodexProducerKeys: Set<String> = [
        "codex:cu:p0a7e78daaba2c895",
        "codex:cu:p3c27f997569eb3c5",
        "codex:cu:p729401cc9d1a6c56",
        "codex:cu:p234e51301e09ffc7",
        "codex:cu:p002eecef69a30763",
        "codex:cu:pe124366aba063e28",
        "codex:cu:pabb13d25fe728805",
    ]

    private static func artifactVersion(for provider: UsageProvider) -> Int {
        switch provider {
        case .codex:
            // 9: read compressed .jsonl.zst session logs, so every cached Codex window rescans once.
            // 10: never cache a compressed log that failed to decompress.
            // 11: subagent rollouts are their own sessions, so none can claim its parent's session.
            // 12: resumed rollouts share a session ID but have distinct metadata timestamps.
            12
        case .claude, .vertexai:
            // 10: packed Claude rows use unkeyed records and memory-mapped identifiers.
            10
        default:
            1
        }
    }

    private static func defaultCacheRoot() -> URL {
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        return root.appendingPathComponent("CodexBar", isDirectory: true)
    }

    static func cacheFileURL(provider: UsageProvider, cacheRoot: URL? = nil) -> URL {
        let current = self.jsonCacheFileURL(
            provider: provider, version: self.artifactVersion(for: provider), cacheRoot: cacheRoot)
        #if canImport(Compression)
        if provider == .claude || provider == .vertexai {
            return current.deletingPathExtension().appendingPathExtension("json.lzfse")
        }
        #endif
        return current
    }

    static func legacyCacheFileURL(provider: UsageProvider, cacheRoot: URL?) -> URL {
        let version = provider == .claude || provider == .vertexai ? 7 : self.artifactVersion(for: provider)
        return self.jsonCacheFileURL(provider: provider, version: version, cacheRoot: cacheRoot)
    }

    private static func jsonCacheFileURL(provider: UsageProvider, version: Int, cacheRoot: URL?) -> URL {
        let root = cacheRoot ?? self.defaultCacheRoot()
        return root
            .appendingPathComponent("cost-usage", isDirectory: true)
            .appendingPathComponent("\(provider.rawValue)-v\(version).json", isDirectory: false)
    }

    static func load(
        provider: UsageProvider,
        cacheRoot: URL? = nil,
        producerKey: String? = nil,
        persistMigration: Bool = true) -> CostUsageCache
    {
        let url = self.cacheFileURL(provider: provider, cacheRoot: cacheRoot)
        let expectedProducerKey = producerKey ?? self.currentProducerKey(provider: provider)
        let compatibleProducerKeys = producerKey == nil && provider == .codex
            ? self.compatibleCodexProducerKeys
            : []
        if let decoded = self.loadCache(
            at: url,
            expectedProducerKey: expectedProducerKey,
            compatibleProducerKeys: compatibleProducerKeys)
        {
            return decoded
        }
        let legacy = self.legacyCacheFileURL(provider: provider, cacheRoot: cacheRoot)
        if legacy != url, !FileManager.default.fileExists(atPath: url.path),
           let migrated = self.loadCache(
               at: legacy,
               expectedProducerKey: expectedProducerKey,
               compatibleProducerKeys: compatibleProducerKeys)
        {
            if persistMigration {
                self.save(provider: provider, cache: migrated, cacheRoot: cacheRoot, producerKey: producerKey)
            }
            return migrated
        }
        return CostUsageCache()
    }

    private static func loadCache(
        at url: URL,
        expectedProducerKey: String?,
        compatibleProducerKeys: Set<String>) -> CostUsageCache?
    {
        guard let decoded = try? self.read(at: url) else { return nil }
        guard decoded.version == 1 else { return nil }
        if let expectedProducerKey {
            guard decoded.producerKey == expectedProducerKey
                || decoded.producerKey.map(compatibleProducerKeys.contains) == true
            else { return nil }
        }
        return decoded
    }

    static func checkpointURL(for completed: URL) -> URL {
        completed.deletingPathExtension().appendingPathExtension("checkpoint.\(completed.pathExtension)")
    }

    struct Revision: Equatable {
        let snapshot: CostUsageScanner.CodexFileMetadata
        let overlay: CostUsageScanner.CodexFileMetadata
    }

    private struct ResidentCache {
        let revision: Revision
        let cache: CostUsageCache
    }

    private static let residentLock = NSLock()
    private nonisolated(unsafe) static var residentCaches: [UsageProvider: ResidentCache] = [:]

    static func revision(for completed: URL) -> Revision {
        let snapshot = CostUsageScanner.codexFileMetadata(fileURL: completed)
        let overlayURL = completed.appendingPathExtension("\(snapshot.snapshotID ?? "missing").sqlite")
        return Revision(snapshot: snapshot, overlay: CostUsageScanner.codexFileMetadata(fileURL: overlayURL))
    }

    static func loadForScan(
        provider: UsageProvider, cacheRoot: URL?, useResidentCache: Bool
    ) -> (CostUsageCache, Bool, Revision) {
        let completed = self.cacheFileURL(provider: provider, cacheRoot: cacheRoot)
        let revision = self.revision(for: completed)
        if let interrupted = self.loadCheckpoint(provider: provider, cacheRoot: cacheRoot) {
            return (interrupted, true, revision)
        }
        if let resident = self.residentLock.withLock({ self.residentCaches[provider] }),
           resident.revision == revision
        {
            return (resident.cache, false, revision)
        }
        let cache = self.load(provider: provider, cacheRoot: cacheRoot, persistMigration: false)
        if useResidentCache, cache.lastScanUnixMs != 0, revision.snapshot.fileId != nil,
           self.revision(for: completed) == revision
        {
            self.remember(cache, revision: revision, provider: provider)
        }
        return (cache, false, revision)
    }

    private static func remember(_ cache: CostUsageCache, revision: Revision, provider: UsageProvider) {
        let resident = ResidentCache(revision: revision, cache: cache)
        self.residentLock.withLock { self.residentCaches[provider] = resident }
    }

    @discardableResult
    static func finishScan(
        provider: UsageProvider, cache: CostUsageCache, cacheRoot: URL?, changedPaths: Set<String>,
        previous: Revision?, useResidentCache: Bool, skipWrite: Bool = false) -> Revision?
    {
        let completed = self.cacheFileURL(provider: provider, cacheRoot: cacheRoot)
        if let previous {
            guard self.revision(for: completed) == previous else { return nil }
        }
        var cache = cache
        cache.producerKey = self.currentProducerKey(provider: provider)
        let saved: Bool
        var updatedOverlay = false
        #if canImport(SQLite3)
        if skipWrite {
            saved = true
        } else if let previous, let snapshotID = previous.snapshot.snapshotID {
            func matchesRevision() -> Bool {
                let current = self.revision(for: completed)
                // sqlite3_open creates an empty database for the first overlay transaction.
                return current.snapshot == previous.snapshot && (current.overlay == previous.overlay
                    || (previous.overlay.fileId == nil && current.overlay.size == 0))
            }
            do {
                try CostUsageCacheOverlay.write(
                    url: URL(fileURLWithPath: previous.overlay.path), snapshot: snapshotID, cache: cache, paths: changedPaths,
                    checkRevision: matchesRevision)
                try? FileManager.default.removeItem(at: self.checkpointURL(for: completed))
                saved = true
                updatedOverlay = true
            } catch CostUsageCacheOverlay.Failure.staleSnapshot {
                return nil
            } catch {
                guard matchesRevision() else { return nil }
                // A cache is disposable. Replacing its snapshot invalidates a damaged overlay.
                saved = self.save(provider: provider, cache: cache, cacheRoot: cacheRoot)
            }
        } else {
            saved = self.save(provider: provider, cache: cache, cacheRoot: cacheRoot)
        }
        #else
        saved = skipWrite || self.save(provider: provider, cache: cache, cacheRoot: cacheRoot)
        #endif
        guard saved else { return nil }
        let revision = self.revision(for: completed)
        if updatedOverlay, revision.snapshot != previous?.snapshot { return nil }
        if skipWrite, revision != previous { return nil }
        if useResidentCache { self.remember(cache, revision: revision, provider: provider) }
        return revision
    }

    private static func loadCheckpoint(provider: UsageProvider, cacheRoot: URL?) -> CostUsageCache? {
        let completed = self.cacheFileURL(provider: provider, cacheRoot: cacheRoot)
        let checkpoint = self.checkpointURL(for: completed)
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        guard let modified = (try? checkpoint.resourceValues(forKeys: keys))?.contentModificationDate else {
            return nil
        }
        let overlayURL = URL(fileURLWithPath: self.revision(for: completed).overlay.path)
        let completedAt = [completed, overlayURL].compactMap {
            (try? $0.resourceValues(forKeys: keys))?.contentModificationDate
        }.max()
        if let completedAt, completedAt >= modified
        {
            return nil
        }
        return self.loadCache(
            at: checkpoint, expectedProducerKey: self.currentProducerKey(provider: provider),
            compatibleProducerKeys: [])
    }

    @discardableResult
    static func save(
        provider: UsageProvider,
        cache: CostUsageCache,
        cacheRoot: URL? = nil,
        producerKey: String? = nil,
        checkpoint: Bool = false) -> Bool
    {
        defer { CostUsageScanExecutor.releaseFreeMallocPages() }
        let completed = self.cacheFileURL(provider: provider, cacheRoot: cacheRoot)
        let checkpointURL = self.checkpointURL(for: completed)
        let url = checkpoint ? checkpointURL : completed
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cutoff = Date().addingTimeInterval(-3600)
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
        if let candidates = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys)) {
            for candidate in candidates {
                let name = candidate.lastPathComponent
                guard name.hasPrefix(".tmp-"), name.hasSuffix(".json"),
                      let properties = try? candidate.resourceValues(forKeys: keys),
                      properties.isRegularFile == true,
                      let modified = properties.contentModificationDate, modified < cutoff
                else { continue }
                try? FileManager.default.removeItem(at: candidate)
            }
        }

        var cache = cache
        cache.producerKey = producerKey ?? self.currentProducerKey(provider: provider)

        let tmp = dir.appendingPathComponent(".tmp-\(UUID().uuidString).json", isDirectory: false)
        do {
            try self.write(cache, to: tmp, compressed: url.pathExtension == "lzfse")
            let oldOverlay = checkpoint ? nil : self.revision(for: completed).overlay
            // Both paths are in the same directory. Rename replaces the cache atomically.
            guard rename(tmp.path, url.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            if !checkpoint { try? FileManager.default.removeItem(at: checkpointURL) }
            if let oldOverlay, oldOverlay.fileId != nil {
                try? FileManager.default.removeItem(atPath: oldOverlay.path)
            }
            return true
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            CostUsageScanner.log.warning(
                "Could not save cost usage cache",
                metadata: ["cache": url.lastPathComponent, "error": error.localizedDescription])
            return false
        }
    }

    private enum CacheError: Error { case invalidJSON, invalidRecord }
    private static let maxRecordSize = 64 * 1024 * 1024

    // Decode one files dictionary member at a time for both the legacy and compressed formats.
    static func read(at url: URL) throws -> CostUsageCache {
        let revision = self.revision(for: url)
        var cache = try self.readSnapshot(at: url)
        #if canImport(SQLite3)
        if let snapshotID = revision.snapshot.snapshotID, revision.overlay.size > 0 {
            try CostUsageCacheOverlay.read(
                url: URL(fileURLWithPath: revision.overlay.path), snapshot: snapshotID, cache: &cache)
        }
        #endif
        return cache
    }

    private static func readSnapshot(at url: URL) throws -> CostUsageCache {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let chunkSize = 64 * 1024
        #if canImport(Compression)
        if url.pathExtension == "lzfse" {
            let arena = try self.readIdentifierArena(from: handle)
            let stream = try InputFilter<Data>(.decompress, using: .lzfse) { try handle.read(upToCount: $0) }
            return try self.decodeRecords(arena: arena) { try stream.readData(ofLength: $0) }
        }
        #endif
        return try self.decode { try handle.read(upToCount: chunkSize) }
    }

    private static func decode(readChunk: () throws -> Data?) throws -> CostUsageCache {
        let decoder = JSONDecoder()
        let filesKey = Data(#""files""#.utf8)
        var header = Data([0x7B])
        var member = Data()
        var files: [String: CostUsageFileUsage] = [:]
        var depth = 0
        var inFiles = false
        var inString = false
        var escaped = false
        var finished = false

        func append(_ bytes: UnsafeBufferPointer<UInt8>.SubSequence) throws {
            guard !bytes.isEmpty, let base = bytes.base.baseAddress else { return }
            // A corrupt cache is rebuildable. Bound the pending member even if it has no delimiter.
            guard member.count + bytes.count <= Self.maxRecordSize else {
                CostUsageScanner.log.warning(
                    "Cost usage cache entry exceeded 64 MiB, discarding cache")
                throw CacheError.invalidJSON
            }
            member.append(base.advanced(by: bytes.startIndex), count: bytes.count)
        }

        func flushMember() throws {
            defer { member.removeAll(keepingCapacity: true) }
            if inFiles {
                guard member.contains(where: { !Self.isJSONWhitespace($0) }) else { return }
                try autoreleasepool {
                    member.insert(0x7B, at: member.startIndex)
                    member.append(0x7D)
                    let (path, usage) = try Self.decodeFileRecord(member, decoder: decoder)
                    files[path] = usage
                }
            } else {
                header.append(member)
            }
        }

        func decodeChunk() throws -> Bool {
            guard let chunk = try readChunk(), !chunk.isEmpty else { return false }
            try chunk.withUnsafeBytes { buffer in
                let bytes = buffer.bindMemory(to: UInt8.self)
                var start = 0
                for index in bytes.indices {
                    let byte = bytes[index]
                    if inString {
                        if escaped {
                            escaped = false
                        } else if byte == 0x5C {
                            escaped = true
                        } else if byte == 0x22 {
                            inString = false
                        }
                        continue
                    }
                    if depth == 0 {
                        if Self.isJSONWhitespace(byte) { continue }
                        guard byte == 0x7B, !finished else { throw CacheError.invalidJSON }
                        depth = 1
                        start = index + 1
                        continue
                    }
                    switch byte {
                    case 0x22: inString = true
                    case 0x7B, 0x5B: // { [
                        if depth == 1, byte == 0x7B {
                            try append(bytes[start..<index])
                            let key = member.drop(while: Self.isJSONWhitespace)
                            if key.starts(with: filesKey),
                               key.dropFirst(filesKey.count).filter({ !Self.isJSONWhitespace($0) }) == [0x3A]
                            {
                                header.append(member)
                                header.append(contentsOf: [0x7B, 0x7D])
                                inFiles = true
                                member.removeAll(keepingCapacity: true)
                                start = index + 1
                            } else {
                                start = index
                            }
                        }
                        depth += 1
                    case 0x7D, 0x5D, 0x2C: // } ] ,
                        if depth == (inFiles ? 2 : 1), byte != 0x5D {
                            try append(bytes[start..<index])
                            try flushMember()
                            if !inFiles { header.append(byte) }
                            start = index + 1
                            if byte == 0x7D {
                                finished = depth == 1
                                inFiles = false
                            }
                        }
                        if byte != 0x2C { depth -= 1 }
                    default: break
                    }
                }
                if depth > 0 { try append(bytes[start...]) }
            }
            return true
        }
        while try autoreleasepool(invoking: decodeChunk) {}
        guard finished, depth == 0 else { throw CacheError.invalidJSON }
        var cache = try decoder.decode(CostUsageCache.self, from: header)
        cache.files = files
        return cache
    }

    #if canImport(Compression)
    // Map the same open inode used for the compressed records. A concurrent cache replacement
    // can then only affect the next reader, and the OS can reclaim the clean identifier pages.
    private static func readIdentifierArena(from handle: FileHandle) throws -> Data {
        let prefixSize = MemoryLayout<UInt64>.size
        guard let prefix = try handle.read(upToCount: prefixSize), prefix.count == prefixSize,
              let length = Int(exactly: prefix.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).littleEndian }),
              let count = Int(exactly: try handle.seekToEnd()), length < count - prefixSize
        else { throw CacheError.invalidRecord }
        let end = prefixSize + length
        try handle.seek(toOffset: UInt64(end))
        guard length > 0 else { return Data() }
        let pointer = mmap(nil, end, PROT_READ, MAP_PRIVATE, handle.fileDescriptor, 0)
        guard let pointer, pointer != MAP_FAILED else { throw CacheError.invalidRecord }
        return Data(bytesNoCopy: pointer, count: end, deallocator: .unmap)[prefixSize..<end]
    }
    #endif

    // A length prefix lets the new reader hand each file straight to Foundation without
    // traversing all its JSON bytes to find the end of the record.
    private static func decodeRecords(arena: Data, read: (Int) throws -> Data?) throws -> CostUsageCache {
        func record() throws -> Data? {
            guard let prefix = try read(4), !prefix.isEmpty else { return nil }
            guard prefix.count == 4 else { throw CacheError.invalidRecord }
            let size = Int(prefix.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian })
            guard (1...Self.maxRecordSize).contains(size), let data = try read(size), data.count == size
            else { throw CacheError.invalidRecord }
            return data
        }

        let decoder = JSONDecoder()
        decoder.userInfo[.claudeIdentifierArena] = arena
        guard let header = try record() else { throw CacheError.invalidRecord }
        var cache = try decoder.decode(CostUsageCache.self, from: header)
        while try autoreleasepool(invoking: {
            guard let data = try record() else { return false }
            let (path, usage) = try Self.decodeFileRecord(data, decoder: decoder)
            cache.files[path] = usage
            return true
        }) {}
        return cache
    }

    private static func decodeFileRecord(_ data: Data, decoder: JSONDecoder) throws -> (String, CostUsageFileUsage) {
        var entries = try decoder.decode([String: CostUsageFileUsage].self, from: data)
        guard entries.count == 1, let path = entries.keys.first, let usage = entries.removeValue(forKey: path)
        else { throw CacheError.invalidRecord }
        return (path, usage)
    }

    private static func encodeRecords(
        _ cache: CostUsageCache, paths: [String], write: (Data) throws -> Void) throws
    {
        func record(_ data: Data) throws {
            guard (1...Self.maxRecordSize).contains(data.count) else { throw CacheError.invalidRecord }
            let length = UInt32(data.count).littleEndian
            try write(withUnsafeBytes(of: length) { Data($0) })
            try write(data)
        }

        let encoder = JSONEncoder()
        var header = cache
        header.files = [:]
        try record(encoder.encode(header))
        var offset = 0
        for path in paths {
            guard let usage = cache.files[path] else { continue }
            encoder.userInfo[.claudeIdentifierOffset] = offset
            try autoreleasepool { try record(encoder.encode([path: usage])) }
            offset += usage.claudeRows?.identifierBytes.count ?? 0
        }
    }

    private static func isJSONWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09
    }

    private static func write(_ cache: CostUsageCache, to url: URL, compressed: Bool) throws {
        try Data().write(to: url, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        #if canImport(Compression)
        if compressed {
            let length = cache.files.values.reduce(0) { $0 + ($1.claudeRows?.identifierBytes.count ?? 0) }
            try handle.write(contentsOf: withUnsafeBytes(of: UInt64(length).littleEndian) { Data($0) })
            let paths = cache.files.keys.sorted()
            for path in paths {
                if let bytes = cache.files[path]?.claudeRows?.identifierBytes, !bytes.isEmpty {
                    try handle.write(contentsOf: bytes)
                }
            }
            let stream = try OutputFilter(.compress, using: .lzfse) { data in
                if let data { try handle.write(contentsOf: data) }
            }
            try self.encodeRecords(cache, paths: paths) { try stream.write($0) }
            try stream.finalize()
            try handle.synchronize()
            try handle.close()
            return
        }
        #endif
        try self.encode(cache) { try handle.write(contentsOf: $0) }
        try handle.synchronize()
        try handle.close()
    }

    private static func encode(_ cache: CostUsageCache, write: (Data) throws -> Void) throws {
        let encoder = JSONEncoder()
        var metadata = cache
        metadata.files = [:]
        let header = try encoder.encode(metadata)
        guard let range = header.range(of: Data(#""files":{}"#.utf8)) else { throw CacheError.invalidJSON }
        try write(header[..<(range.upperBound - 1)])
        let separator = Data([0x2C])
        for (index, entry) in cache.files.enumerated() {
            try autoreleasepool {
                let member = try encoder.encode([entry.key: entry.value])
                if index > 0 { try write(separator) }
                try write(member.dropFirst().dropLast())
            }
        }
        try write(header[(range.upperBound - 1)...])
    }

    static func currentProducerKey(
        provider: UsageProvider,
        parserHash: String = CodexParserHash.value) -> String?
    {
        guard provider == .codex else { return nil }
        return "\(provider.rawValue):cu:p\(parserHash)"
    }
}

struct CostUsageCheckpointProgress {
    private var lastSave = ContinuousClock.now
    private var files = 0

    mutating func shouldSave(readFile: Bool) -> Bool {
        if readFile { self.files += 1 }
        guard self.files > 0, self.files >= 250 || ContinuousClock.now - self.lastSave >= .seconds(60) else {
            return false
        }
        self.files = 0
        self.lastSave = ContinuousClock.now
        return true
    }
}

struct CostUsageCache: Codable {
    var version: Int = 1
    var producerKey: String?
    var lastScanUnixMs: Int64 = 0
    var scanSinceKey: String?
    var scanUntilKey: String?
    var codexCatalogPriceKeys: [String: String]?
    var codexPriorityMetadataKey: String?
    var codexPriorityTurnKeys: [String: String]?
    var codexPriorityTurnIDsByDay: [String: [String]]?
    var codexSessionIndex: [String: CostUsageScanner.CodexSessionIndexEntry]?
    var codexCheckpoint: CostUsageScanner.CodexCheckpoint?

    /// filePath -> file usage
    var files: [String: CostUsageFileUsage] = [:]

    /// dayKey -> model -> packed usage
    var days: [String: [String: [Int]]] = [:]

    /// rootPath -> mtime (for Claude roots)
    var roots: [String: Int64]?
}

struct CostUsageFileUsage: Codable {
    var mtimeUnixMs: Int64
    var size: Int64
    var days: [String: [String: [Int]]]
    var parsedBytes: Int64?
    var checkpointFingerprint: UInt64?
    var fileIdentity: String?
    var finalClaudeAccount: String?
    var lastModel: String?
    var lastTotals: CostUsageCodexTotals?
    var lastCountedTotals: CostUsageCodexTotals?
    var lastRawTotalsBaseline: CostUsageCodexTotals?
    var hasDivergentTotals: Bool?
    var lastCodexTurnID: String?
    var sessionId: String?
    var codexRolloutTimestamp: String?
    var codexScanWindow: CostUsageScanner.FileScanWindow?
    var forkedFromId: String?
    var codexCostNanos: [String: [String: Int64]]?
    var codexPrioritySurchargeNanos: [String: [String: Int64]]?
    var codexStandardCostNanos: [String: [String: Int64]]?
    var codexPriorityCostNanos: [String: [String: Int64]]?
    var codexStandardTokens: [String: [String: Int]]?
    var codexPriorityTokens: [String: [String: Int]]?
    var codexTurnIDs: [String]?
    var codexRows: [CostUsageScanner.CodexUsageRow]?
    var codexPricingBatches: [CostUsageScanner.CodexPricingBatch]?
    var claudeRows: CostUsageScanner.ClaudeStoredRows?
    var claudeScanWindow: CostUsageScanner.FileScanWindow?
}

struct CostUsageCodexTotals: Codable {
    var input: Int
    var cached: Int
    var output: Int
}
