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

        return checkpoint
    }
}
