import Foundation

extension CostUsageScanner {
    /// A resident scanner can confirm that an earlier report is still current with metadata alone.
    /// Keep just the latest report per provider, without retaining the parsed transcript cache.
    struct IdleScanInputs: Equatable {
        let range: CostUsageDayRange
        let roots: [URL]
        let files: [String: CodexFileMetadata]
        var cache: CostUsageCacheIO.Revision
        var checkpoint: CodexFileMetadata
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
        let completedURL = URL(fileURLWithPath: before.cache.snapshot.path)
        var scannedInputs = before
        scannedInputs.cache = CostUsageCacheIO.revision(for: completedURL)
        scannedInputs.checkpoint = Self.codexFileMetadata(fileURL: CostUsageCacheIO.checkpointURL(for: completedURL))
        // Keep the earlier transcript metadata. An append during the scan will differ on the next pass.
        // A refresh interval can defer changed inputs, so only remember a completed save.
        let completed = before.cache != scannedInputs.cache && scannedInputs.cache.snapshot.fileId != nil
            && scannedInputs.checkpoint.fileId == nil
        self.idleScansLock.withLock {
            self.idleScans[provider] = completed
                ? IdleScan(inputs: scannedInputs, report: report, confirmedAt: .now) : nil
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
            let resolved = root.resolvingSymlinksInPath()
            let complete = try Self.walkTranscriptMetadata(
                root: resolved, provider: provider, checkCancellation: checkCancellation)
            { metadata in
                files[metadata.path] = metadata
            }
            if !complete { return nil }
        }
        for url in sideFiles {
            let metadata = Self.codexFileMetadata(fileURL: url)
            files[metadata.path] = metadata
        }
        let cacheURL = CostUsageCacheIO.cacheFileURL(provider: provider, cacheRoot: options.cacheRoot)
        let checkpointURL = CostUsageCacheIO.checkpointURL(for: cacheURL)
        return IdleScanInputs(
            range: range, roots: roots, files: files, cache: CostUsageCacheIO.revision(for: cacheURL),
            checkpoint: Self.codexFileMetadata(fileURL: checkpointURL),
            zstdPath: provider == .codex ? CostUsageLogFile.zstdPath : nil)
    }
}
