import Foundation

/// Watches claude-swap's state folder so a login switch shows within a moment instead of at the next
/// provider refresh. It only notices changes; the caller re-reads the files it already reads.
/// The folder catches atomic replaces (write-new-then-rename). Sources on named files
/// catch in-place writes. Events are coalesced, file sources are re-opened after a replace, and
/// a missing or replaced folder is re-attached: at once when possible, otherwise on a slow retry.
final class ClaudeSwapStateWatcher: @unchecked Sendable {
    private static let sharedQueue = DispatchQueue(
        label: "com.zain.agentmeter.claude-swap-watch",
        qos: .utility)

    private let directory: URL
    private let retryInterval: TimeInterval
    private let filename: String?
    private let relatedFiles: [String]
    private let queue: DispatchQueue
    private let onChangedFiles: @Sendable (Set<String>) -> Void
    private var directorySource: DispatchSourceFileSystemObject?
    private var fileSources: [DispatchSourceFileSystemObject] = []
    private var pending: DispatchWorkItem?
    private var notifyAfterAttach = false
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

    convenience init(
        directory: URL, filename: String? = "sequence.json", relatedFiles: [String] = [], retryInterval: TimeInterval = 5,
        onChange: @escaping @Sendable () -> Void)
    {
        self.init(
            directory: directory,
            filename: filename,
            relatedFiles: relatedFiles,
            retryInterval: retryInterval,
            onChangedFiles: { _ in onChange() })
    }

    init(
        directory: URL, filename: String? = "sequence.json", relatedFiles: [String] = [], retryInterval: TimeInterval = 5,
        onChangedFiles: @escaping @Sendable (Set<String>) -> Void)
    {
        self.directory = directory
        self.filename = filename
        self.relatedFiles = relatedFiles
        self.retryInterval = retryInterval
        self.queue = Self.sharedQueue
        self.onChangedFiles = onChangedFiles
        self.queue.async { [self] in self.attach(notify: false) }
    }

    deinit {
        self.stopped = true
        self.directorySource?.cancel()
        self.fileSources.forEach { $0.cancel() }
        self.pending?.cancel()
        self.retry?.cancel()
    }

    /// Watch the nearest existing parent while waiting for a state directory to be created.
    private func attach(notify: Bool) {
        guard !self.stopped else { return }
        self.directorySource?.cancel()
        self.retry?.cancel()
        self.retry = nil
        self.directorySource = self.makeSource(self.directory.path, mask: [.write, .rename, .delete]) { [weak self] event in
            guard let self else { return }
            // The folder itself moved or vanished: its descriptor is stale, so start over.
            if !event.isDisjoint(with: [.rename, .delete]) {
                self.attach(notify: true)
            } else {
                self.scheduleStampCheck()
            }
        }
        self.openFileSources()
        self.stamps = self.fileStamps()
        if self.directorySource == nil {
            if self.watchForMissingDirectory() { return }
            // Retry only when descriptors cannot be opened, such as during a permissions change.
            let work = DispatchWorkItem { [weak self] in self?.attach(notify: true) }
            self.retry = work
            self.queue.asyncAfter(deadline: .now() + self.retryInterval, execute: work)
        } else if notify {
            self.notifyAfterAttach = true
            self.scheduleStampCheck()
        }
    }

    private func watchForMissingDirectory() -> Bool {
        let fileManager = FileManager.default
        var child = self.directory
        guard !fileManager.fileExists(atPath: child.path) else { return false }
        var parent = child.deletingLastPathComponent()
        while parent.path != child.path, !fileManager.fileExists(atPath: parent.path) {
            child = parent
            parent = parent.deletingLastPathComponent()
        }
        let missingPath = child.path
        self.directorySource = self.makeSource(parent.path, mask: [.write, .rename, .delete]) { [weak self] event in
            if !event.isDisjoint(with: [.rename, .delete]) || FileManager.default.fileExists(atPath: missingPath) {
                self?.attach(notify: true)
            }
        }
        // Check once after arming the source in case the missing path appeared during setup.
        if self.directorySource != nil, fileManager.fileExists(atPath: missingPath) {
            self.attach(notify: true)
        }
        return self.directorySource != nil
    }

    private func openFileSources() {
        guard let filename = self.filename else { return }
        self.fileSources.forEach { $0.cancel() }
        self.fileSources = ([filename] + self.relatedFiles).compactMap { name in
            self.makeSource(
                self.directory.appendingPathComponent(name).path, mask: [.write, .extend, .rename, .delete]
            ) { [weak self] _ in self?.scheduleStampCheck() }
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

    private func scheduleStampCheck() {
        guard self.pending == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pending = nil
            // Check stamps once per burst. Rebind only when a tracked descriptor changed, not for
            // every write in the directory or every in-place update of the same file.
            let current = self.fileStamps()
            var changedNames: Set<String> = []
            for (name, stamp) in current where self.stamps[name] != stamp {
                changedNames.insert(name)
            }
            for name in self.stamps.keys where current[name] == nil {
                changedNames.insert(name)
            }
            let changed = !changedNames.isEmpty
            if current.count != self.stamps.count ||
                current.contains(where: { self.stamps[$0.key]?.inode != $0.value.inode })
            {
                self.openFileSources()
            }
            self.stamps = current
            let notify = changed || self.notifyAfterAttach
            self.notifyAfterAttach = false
            if notify { self.onChangedFiles(changedNames) }
        }
        self.pending = work
        self.queue.asyncAfter(deadline: .now() + Self.debounce, execute: work)
    }
}
