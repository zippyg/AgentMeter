import Foundation

extension CostUsageScanner {
    /// A resident scanner can confirm that an earlier report is still current with metadata alone.
    /// Keep just the latest report per provider, without retaining the parsed transcript cache.
    struct IdleScanInputs: Equatable {
        let range: CostUsageDayRange
        let roots: [URL]
        let files: [String: CodexFileMetadata]
        var cache: CodexFileMetadata
        var checkpoint: CodexFileMetadata
        let claudeFilter: ClaudeLogProviderFilter
        let zstdPath: String?
    }

    private struct IdleScan {
        let inputs: IdleScanInputs
        let report: CostUsageDailyReport
        let confirmedAt: ContinuousClock.Instant
    }

    private static let idleScansLock = NSLock()
    private nonisolated(unsafe) static var idleScans: [UsageProvider: IdleScan] = [:]

    static func scanOrReuseReport(
        provider: UsageProvider,
        inputs: () throws -> IdleScanInputs?,
        scan: () throws -> CostUsageDailyReport) throws -> CostUsageDailyReport
    {
        guard let before = try inputs() else { return try scan() }
        if let previous = self.idleScansLock.withLock({ self.idleScans[provider] }),
           before.checkpoint.fileId == nil, previous.inputs == before,
           ContinuousClock.now - previous.confirmedAt < .seconds(1_800)
        {
            return previous.report
        }

        let report = try scan()
        guard let after = try inputs() else { return report }
        self.idleScansLock.withLock {
            var scannedInputs = before
            scannedInputs.cache = after.cache
            scannedInputs.checkpoint = after.checkpoint
            // A refresh interval can defer a changed input. Only remember reports from a completed save.
            let completed = before.cache != after.cache && after.cache.fileId != nil && after.checkpoint.fileId == nil
            self.idleScans[provider] = completed && scannedInputs == after
                ? IdleScan(inputs: after, report: report, confirmedAt: .now) : nil
        }
        return report
    }

    static func idleScanInputs(
        provider: UsageProvider,
        roots: [URL],
        sideFiles: [URL],
        range: CostUsageDayRange,
        options: Options,
        checkCancellation: CancellationCheck?) throws -> IdleScanInputs?
    {
        var files: [String: CodexFileMetadata] = [:]
        for root in roots {
            try checkCancellation?()
            var enumerationFailed = false
            let keys: Set<URLResourceKey> = [.isSymbolicLinkKey]
            let resolved = root.resolvingSymlinksInPath()
            guard FileManager.default.fileExists(atPath: resolved.path) else { continue }
            let enumerator = FileManager.default.enumerator(
                at: resolved, includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles, .skipsPackageDescendants],
                errorHandler: { _, _ in
                    enumerationFailed = true
                    return false
                })
            guard let enumerator else { return nil }
            while let url = enumerator.nextObject() as? URL {
                try checkCancellation?()
                if CostUsageScanStatus.readable(provider, name: url.lastPathComponent) {
                    let metadata = Self.codexFileMetadata(fileURL: url)
                    files[metadata.path] = metadata
                    continue
                }
                if provider == .codex, (try? url.resourceValues(forKeys: keys))?.isSymbolicLink == true {
                    var isDirectory: ObjCBool = false
                    if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                       isDirectory.boolValue
                    {
                        // A partition lookup can follow a linked directory that enumeration skips.
                        return nil
                    }
                }
            }
            if enumerationFailed { return nil }
        }
        for url in sideFiles {
            let metadata = Self.codexFileMetadata(fileURL: url)
            files[metadata.path] = metadata
        }
        let cacheURL = CostUsageCacheIO.cacheFileURL(provider: provider, cacheRoot: options.cacheRoot)
        let checkpointURL = CostUsageCacheIO.checkpointURL(for: cacheURL)
        return IdleScanInputs(
            range: range, roots: roots, files: files, cache: Self.codexFileMetadata(fileURL: cacheURL),
            checkpoint: Self.codexFileMetadata(fileURL: checkpointURL), claudeFilter: options.claudeLogProviderFilter,
            zstdPath: provider == .codex ? CostUsageLogFile.zstdPath : nil)
    }
}
