import Foundation

/// Watches claude-swap's state folder so a login switch shows within a moment instead of at the next
/// provider refresh. It only notices changes; the caller re-reads the files it already reads.
/// The folder catches atomic replaces (write-new-then-rename). Sources on named files
/// catch in-place writes. Events are coalesced, file sources are re-opened after a replace, and
/// a missing or replaced folder is re-attached: at once when possible, otherwise on a slow retry.
final class ClaudeSwapStateWatcher: @unchecked Sendable {
    private let directory: URL
    private let retryInterval: TimeInterval
    private let filename: String?
    private let relatedFiles: [String]
    private let queue = DispatchQueue(label: "com.zain.agentmeter.claude-swap-watch")
    private let onChange: @Sendable () -> Void
    private var directorySource: DispatchSourceFileSystemObject?
    private var fileSources: [DispatchSourceFileSystemObject] = []
    private var pending: DispatchWorkItem?
    private var retry: DispatchWorkItem?
    private var stopped = false
    private var stamps: [String: FileStamp] = [:]
    static let debounce: TimeInterval = 0.25

    private struct FileStamp: Equatable {
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanoseconds: Int
    }

    init(
        directory: URL, filename: String? = "sequence.json", relatedFiles: [String] = [], retryInterval: TimeInterval = 5,
        onChange: @escaping @Sendable () -> Void)
    {
        self.directory = directory
        self.filename = filename
        self.relatedFiles = relatedFiles
        self.retryInterval = retryInterval
        self.onChange = onChange
        self.queue.async { [self] in self.attach(notify: false) }
    }

    deinit {
        self.stopped = true
        self.directorySource?.cancel()
        self.fileSources.forEach { $0.cancel() }
        self.pending?.cancel()
        self.retry?.cancel()
    }

    /// Opens the folder source, or schedules another try while the folder is missing.
    private func attach(notify: Bool) {
        guard !self.stopped else { return }
        self.directorySource?.cancel()
        self.directorySource = self.makeSource(self.directory.path, mask: [.write, .rename, .delete]) { [weak self] event in
            guard let self else { return }
            // The folder itself moved or vanished: its descriptor is stale, so start over.
            if !event.isDisjoint(with: [.rename, .delete]) {
                self.attach(notify: true)
            } else {
                let current = self.fileStamps()
                guard current != self.stamps else { return }
                self.stamps = current
                self.openFileSources()
                self.changed()
            }
        }
        self.openFileSources()
        self.stamps = self.fileStamps()
        if self.directorySource == nil {
            let work = DispatchWorkItem { [weak self] in self?.attach(notify: true) }
            self.retry = work
            self.queue.asyncAfter(deadline: .now() + self.retryInterval, execute: work)
        } else if notify {
            self.changed()
        }
    }

    private func openFileSources() {
        guard let filename = self.filename else { return }
        self.fileSources.forEach { $0.cancel() }
        self.fileSources = ([filename] + self.relatedFiles).compactMap { name in
            self.makeSource(
                self.directory.appendingPathComponent(name).path, mask: [.write, .extend, .rename, .delete]
            ) { [weak self] event in
                guard let self else { return }
                if !event.isDisjoint(with: [.rename, .delete]) {
                    self.openFileSources()
                } else if let stamp = self.fileStamp(name), stamp.inode == self.stamps[name]?.inode {
                    self.stamps[name] = stamp
                }
                self.changed()
            }
        }
    }

    private func fileStamps() -> [String: FileStamp] {
        let names: [String] = if let filename = self.filename {
            [filename] + self.relatedFiles
        } else {
            ((try? FileManager.default.contentsOfDirectory(atPath: self.directory.path)) ?? []).filter {
                !$0.hasPrefix(".") && $0.hasSuffix(".json")
            }
        }
        return Dictionary(uniqueKeysWithValues: Set(names).compactMap { name in
            self.fileStamp(name).map { (name, $0) }
        })
    }

    private func fileStamp(_ name: String) -> FileStamp? {
        var info = stat()
        guard stat(self.directory.appendingPathComponent(name).path, &info) == 0 else { return nil }
        return FileStamp(
            inode: info.st_ino, size: info.st_size,
            seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
    }

    private func makeSource(
        _ path: String, mask: DispatchSource.FileSystemEvent,
        handler: @escaping (DispatchSource.FileSystemEvent) -> Void) -> DispatchSourceFileSystemObject?
    {
        let descriptor = open(path, O_EVTONLY)
        guard descriptor >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: mask, queue: self.queue)
        source.setEventHandler { [weak source] in handler(source?.data ?? []) }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        return source
    }

    private func changed() {
        guard self.pending == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.pending = nil
            self?.onChange()
        }
        self.pending = work
        self.queue.asyncAfter(deadline: .now() + Self.debounce, execute: work)
    }
}
