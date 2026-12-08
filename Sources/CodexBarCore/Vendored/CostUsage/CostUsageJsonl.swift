import Foundation

package enum CostUsageJsonl {
    package struct Line {
        package let bytes: Data
        package let wasTruncated: Bool
        let isUnterminated: Bool

        init(bytes: Data, wasTruncated: Bool, isUnterminated: Bool = false) {
            self.bytes = bytes
            self.wasTruncated = wasTruncated
            self.isUnterminated = isUnterminated
        }
    }

    /// Sample the beginning, middle and 256 bytes before a saved newline. This catches ordinary
    /// truncate-and-regrow rewrites without reading the prefix on every append.
    static func checkpointFingerprint(fileURL: URL, offset: Int64) -> UInt64? {
        guard offset > 0, !CostUsageLogFile.isCompressed(fileURL),
              let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }
        do {
            let tailSize = Int(min(256, offset))
            let headSize = Int(min(64, offset - Int64(tailSize)))
            let head = try handle.read(upToCount: headSize) ?? Data()
            let tailStart = offset - Int64(tailSize)
            let middleStart = max(Int64(headSize), min(offset / 2, tailStart - 64))
            let middleSize = Int(min(64, tailStart - middleStart))
            var middle = Data()
            if middleSize > 0 {
                try handle.seek(toOffset: UInt64(middleStart))
                middle = try handle.read(upToCount: middleSize) ?? Data()
            }
            try handle.seek(toOffset: UInt64(tailStart))
            guard head.count == headSize, middle.count == middleSize,
                  let tail = try handle.read(upToCount: tailSize), tail.count == tailSize, tail.last == 0x0A
            else { return nil }
            return [head, middle, tail].reduce(0xcbf29ce484222325) { hash, sample in
                sample.reduce(hash) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
            }
        } catch {
            return nil
        }
    }

    @discardableResult
    package static func scan(
        fileURL: URL,
        offset: Int64 = 0,
        maxLineBytes: Int,
        prefixBytes: Int,
        onLine: (Line) -> Void) throws
        -> Int64
    {
        try self.scan(
            fileURL: fileURL,
            offset: offset,
            maxLineBytes: maxLineBytes,
            prefixBytes: prefixBytes,
            checkCancellation: nil,
            onLine: onLine)
    }

    @discardableResult
    static func scan(
        fileURL: URL,
        offset: Int64 = 0,
        maxLineBytes: Int,
        prefixBytes: Int,
        checkCancellation: (() throws -> Void)? = nil,
        onLine: (Line) -> Void) throws
        -> Int64
    {
        try self.scanToEnd(
            fileURL: fileURL, offset: offset, maxLineBytes: maxLineBytes, prefixBytes: prefixBytes,
            checkCancellation: checkCancellation, onLine: onLine).checkpoint
    }

    struct ScanPosition {
        let checkpoint: Int64
        let endOffset: Int64
    }

    static func scanToEnd(
        fileURL: URL,
        offset: Int64,
        maxLineBytes: Int,
        prefixBytes: Int,
        checkCancellation: (() throws -> Void)?,
        onLine: (Line) -> Void) throws -> ScanPosition
    {
        let handle = try CostUsageLogFile.Reader(url: fileURL)
        defer { handle.close() }

        let startOffset = max(0, offset)
        if startOffset > 0 {
            try handle.seek(toOffset: UInt64(startOffset))
        }

        var current = Data()
        current.reserveCapacity(4 * 1024)
        var lineBytes = 0
        var truncated = false
        var bytesRead: Int64 = 0
        var checkpoint = startOffset

        func appendSegment(_ bytes: UnsafePointer<UInt8>, count: Int) {
            guard count > 0 else { return }
            lineBytes += count
            if current.count < prefixBytes {
                let appendCount = min(prefixBytes - current.count, count)
                if appendCount > 0 {
                    current.append(bytes, count: appendCount)
                }
            }
            if lineBytes > maxLineBytes || lineBytes > prefixBytes {
                truncated = true
            }
        }

        func flushLine(isUnterminated: Bool = false) {
            guard lineBytes > 0 else { return }
            onLine(Line(bytes: current, wasTruncated: truncated, isUnterminated: isUnterminated))
            current.removeAll(keepingCapacity: true)
            lineBytes = 0
            truncated = false
        }

        while true {
            try checkCancellation?()
            let reachedEOF = try autoreleasepool {
                let chunk = try handle.read(upToCount: 256 * 1024) ?? Data()
                if chunk.isEmpty {
                    // Readers can still use a complete final record with no newline. Keep the
                    // incremental checkpoint before it so a write in progress is never lost.
                    flushLine(isUnterminated: true)
                    return true
                }

                try checkCancellation?()
                chunk.withUnsafeBytes { rawBuffer in
                    guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
                    var segmentStart = 0
                    while segmentStart < rawBuffer.count,
                          let newline = memchr(base.advanced(by: segmentStart), 0x0A, rawBuffer.count - segmentStart)
                    {
                        let index = base.distance(to: newline.assumingMemoryBound(to: UInt8.self))
                        appendSegment(base.advanced(by: segmentStart), count: index - segmentStart)
                        flushLine()
                        segmentStart = index + 1
                    }
                    if segmentStart > 0 {
                        checkpoint = startOffset + bytesRead + Int64(segmentStart)
                    }
                    if segmentStart < rawBuffer.count {
                        appendSegment(base.advanced(by: segmentStart), count: rawBuffer.count - segmentStart)
                    }
                }
                bytesRead += Int64(chunk.count)
                return false
            }
            if reachedEOF { break }
            try checkCancellation?()
        }

        return ScanPosition(checkpoint: checkpoint, endOffset: startOffset + bytesRead)
    }
}
