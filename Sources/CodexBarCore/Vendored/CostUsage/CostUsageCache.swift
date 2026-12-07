import Foundation

enum CostUsageCacheIO {
    private static let compatibleCodexProducerKeys: Set<String> = [
        "codex:cu:p0a7e78daaba2c895",
        "codex:cu:p3c27f997569eb3c5",
        "codex:cu:p729401cc9d1a6c56",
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
            // 7: persist the final account marker, including markers after the last usage row.
            7
        default:
            1
        }
    }

    private static func defaultCacheRoot() -> URL {
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        return root.appendingPathComponent("CodexBar", isDirectory: true)
    }

    static func cacheFileURL(provider: UsageProvider, cacheRoot: URL? = nil) -> URL {
        let root = cacheRoot ?? self.defaultCacheRoot()
        let artifactVersion = self.artifactVersion(for: provider)
        return root
            .appendingPathComponent("cost-usage", isDirectory: true)
            .appendingPathComponent("\(provider.rawValue)-v\(artifactVersion).json", isDirectory: false)
    }

    static func load(
        provider: UsageProvider,
        cacheRoot: URL? = nil,
        producerKey: String? = nil) -> CostUsageCache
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

    static func save(
        provider: UsageProvider,
        cache: CostUsageCache,
        cacheRoot: URL? = nil,
        producerKey: String? = nil)
    {
        defer { CostUsageScanExecutor.releaseFreeMallocPages() }
        let url = self.cacheFileURL(provider: provider, cacheRoot: cacheRoot)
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
            try self.write(cache, to: tmp)
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: url)
            }
        } catch {
            try? FileManager.default.removeItem(at: tmp)
        }
    }

    private enum CacheError: Error { case invalidJSON }

    // Keep the existing JSON format. The "files" dictionary holds almost all the data, so decode
    // its members separately and let Foundation validate and decode each member and the header.
    private static func read(at url: URL) throws -> CostUsageCache {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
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
            guard member.count + bytes.count <= 64 * 1024 * 1024 else {
                CostUsageScanner.log.warning(
                    "Cost usage cache entry exceeded 64 MiB, discarding cache",
                    metadata: ["cache": url.lastPathComponent])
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
                    let entry = try decoder.decode([String: CostUsageFileUsage].self, from: member)
                    guard entry.count == 1, let (path, usage) = entry.first else { throw CacheError.invalidJSON }
                    files[path] = usage
                }
            } else {
                header.append(member)
            }
        }

        func readChunk() throws -> Bool {
            guard let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty else { return false }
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
        while try autoreleasepool(invoking: readChunk) {}
        guard finished, depth == 0 else { throw CacheError.invalidJSON }
        var cache = try decoder.decode(CostUsageCache.self, from: header)
        cache.files = files
        return cache
    }

    private static func isJSONWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09
    }

    private static func write(_ cache: CostUsageCache, to url: URL) throws {
        let encoder = JSONEncoder()
        var metadata = cache
        metadata.files = [:]
        let header = try encoder.encode(metadata)
        guard let range = header.range(of: Data(#""files":{}"#.utf8)) else { throw CacheError.invalidJSON }
        try Data().write(to: url, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.write(contentsOf: header[..<(range.upperBound - 1)])
        var separator = Data()
        for (path, usage) in cache.files {
            try autoreleasepool {
                let entry = try encoder.encode([path: usage])
                try handle.write(contentsOf: separator)
                try handle.write(contentsOf: entry.dropFirst().dropLast())
            }
            separator = Data([0x2C])
        }
        try handle.write(contentsOf: header[(range.upperBound - 1)...])
        try handle.close()
    }

    static func currentProducerKey(
        provider: UsageProvider,
        parserHash: String = CodexParserHash.value) -> String?
    {
        guard provider == .codex else { return nil }
        return "\(provider.rawValue):cu:p\(parserHash)"
    }
}

struct CostUsageCache: Codable {
    var version: Int = 1
    var producerKey: String?
    var lastScanUnixMs: Int64 = 0
    var scanSinceKey: String?
    var scanUntilKey: String?
    var codexPricingKey: String?
    var codexPriorityMetadataKey: String?
    var codexPriorityTurnKeys: [String: String]?
    var codexPriorityTurnIDsByDay: [String: [String]]?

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
    var forkedFromId: String?
    var codexCostNanos: [String: [String: Int64]]?
    var codexPrioritySurchargeNanos: [String: [String: Int64]]?
    var codexStandardCostNanos: [String: [String: Int64]]?
    var codexPriorityCostNanos: [String: [String: Int64]]?
    var codexStandardTokens: [String: [String: Int]]?
    var codexPriorityTokens: [String: [String: Int]]?
    var codexTurnIDs: [String]?
    var codexRows: [CostUsageScanner.CodexUsageRow]?
    var claudeRows: [CostUsageScanner.ClaudeUsageRow]?
}

struct CostUsageCodexTotals: Codable {
    var input: Int
    var cached: Int
    var output: Int
}
