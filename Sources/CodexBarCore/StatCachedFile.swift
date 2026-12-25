import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Lightweight lock-guarded file cache keyed by `(path, inode, size, mtime)`.
/// Uses a single POSIX `stat()` call to skip reading and JSON-decoding unchanged config files.
package final class StatCachedFile<Value: Sendable>: @unchecked Sendable {
    private struct Stamp: Equatable {
        let path: String
        let inode: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    private let lock = NSLock()
    private var entries: [String: (stamp: Stamp, value: Value?)] = [:]
    private let maxEntries: Int

    package init(maxEntries: Int = 8) {
        self.maxEntries = max(1, maxEntries)
    }

    package func load(url: URL, parse: (Data) -> Value?) -> Value? {
        let path = url.path
        var info = stat()
        guard stat(path, &info) == 0 else {
            self.lock.withLock { _ = self.entries.removeValue(forKey: path) }
            return nil
        }
        #if canImport(Darwin)
        let modified = info.st_mtimespec
        #else
        let modified = info.st_mtim
        #endif
        let stamp = Stamp(
            path: path,
            inode: info.st_ino,
            size: info.st_size,
            mtimeSec: modified.tv_sec,
            mtimeNsec: modified.tv_nsec)

        if let cached = self.lock.withLock({ self.entries[path] }), cached.stamp == stamp {
            return cached.value
        }

        let value: Value? = (try? Data(contentsOf: url)).flatMap(parse)
        self.lock.withLock {
            if self.entries.count >= self.maxEntries, self.entries[path] == nil {
                self.entries.removeAll(keepingCapacity: true)
            }
            self.entries[path] = (stamp, value)
        }
        return value
    }
}
