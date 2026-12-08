import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

extension CostUsageScanner {
    /// Walking a transcript tree only needs paths and stat records. Keep Foundation URL and
    /// resource-value lookups out of the per-entry loop on macOS.
    static func walkTranscriptMetadata(
        root: URL,
        provider: UsageProvider,
        checkCancellation: CancellationCheck?,
        visit: (CodexFileMetadata) throws -> Void) throws -> Bool
    {
        let rootPath = root.path
        var info = stat()
        if fstatat(AT_FDCWD, rootPath, &info, 0) != 0 { return errno == ENOENT || errno == ENOTDIR }
        #if canImport(Darwin)
        guard let rootName = strdup(rootPath) else { return false }
        defer { free(rootName) }
        var roots: [UnsafeMutablePointer<CChar>?] = [rootName, nil]
        guard let tree = fts_open(&roots, FTS_PHYSICAL | FTS_NOCHDIR | FTS_COMFOLLOW, nil) else { return false }
        defer { fts_close(tree) }
        var complete = true
        while true {
            errno = 0
            guard let item = fts_read(tree) else { return complete && errno == 0 }
            try checkCancellation?()
            let entry = item.pointee
            let kind = Int32(entry.fts_info)
            if kind == FTS_DNR || kind == FTS_ERR || kind == FTS_NS || kind == FTS_DC {
                complete = false
                continue
            }
            guard entry.fts_level > 0, kind != FTS_DP else { continue }
            let path = String(cString: entry.fts_path)
            let name = path.suffix(from: path.lastIndex(of: "/").map { path.index(after: $0) } ?? path.startIndex)
            let hidden = name.first == "." || entry.fts_statp.map { ($0.pointee.st_flags & UInt32(UF_HIDDEN)) != 0 } == true
            if hidden {
                if kind == FTS_D { fts_set(tree, item, FTS_SKIP) }
                continue
            }
            switch kind {
            case FTS_D:
                if name.contains("."),
                   (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isPackageKey]))?.isPackage == true
                {
                    fts_set(tree, item, FTS_SKIP)
                }
            case FTS_F:
                if CostUsageScanStatus.readable(provider, name: String(name)), let info = entry.fts_statp {
                    try visit(Self.fileMetadata(path: path, info: info.pointee))
                }
            case FTS_SL, FTS_SLNONE:
                if provider == .codex {
                    var directory: ObjCBool = false
                    if FileManager.default.fileExists(atPath: path, isDirectory: &directory), directory.boolValue {
                        // The Codex partition lookup can follow linked directories that the walk skips.
                        complete = false
                    } else if CostUsageScanStatus.readable(provider, name: String(name)) {
                        try visit(Self.codexFileMetadata(fileURL: URL(fileURLWithPath: path)))
                    }
                }
            default:
                break
            }
        }
        #else
        var complete = true
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, _ in
                complete = false
                return true
            }) else { return false }
        for case let url as URL in enumerator {
            try checkCancellation?()
            if CostUsageScanStatus.readable(provider, name: url.lastPathComponent) {
                try visit(Self.fileMetadata(fileURL: url, followSymlinks: provider == .codex))
            } else if provider == .codex,
                      (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
            {
                var directory: ObjCBool = false
                if FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), directory.boolValue {
                    complete = false
                }
            }
        }
        return complete
        #endif
    }
}
