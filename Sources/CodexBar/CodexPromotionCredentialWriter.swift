import Darwin
import Foundation

enum CodexPromotionCredentialWriter {
    #if DEBUG
    @TaskLocal static var beforeWriteForTesting: (@Sendable (URL) throws -> Void)?
    @TaskLocal static var beforePublishForTesting: (@Sendable (URL) throws -> Void)?
    #endif

    static func writePrivate(_ data: Data, to destination: URL) throws {
        let fileManager = FileManager.default
        let directory = destination.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        let stagingDirectory = directory.appendingPathComponent(".agentmeter-staged-\(UUID().uuidString)")
        guard mkdir(stagingDirectory.path, 0o700) == 0 else {
            throw Self.posixError(errno, at: stagingDirectory)
        }
        defer { try? fileManager.removeItem(at: stagingDirectory) }
        guard chmod(stagingDirectory.path, 0o700) == 0 else {
            throw Self.posixError(errno, at: stagingDirectory)
        }

        let staged = stagingDirectory.appendingPathComponent(destination.lastPathComponent)
        let descriptor = open(staged.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw Self.posixError(errno, at: staged) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        // Restore owner access even under a restrictive umask, before writing any bytes.
        guard fchmod(descriptor, 0o600) == 0 else { throw Self.posixError(errno, at: staged) }

        #if DEBUG
        try self.beforeWriteForTesting?(staged)
        #endif
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        #if DEBUG
        try self.beforePublishForTesting?(staged)
        #endif
        guard rename(staged.path, destination.path) == 0 else { throw Self.posixError(errno, at: destination) }
    }

    private static func posixError(_ code: Int32, at url: URL) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: url.path])
    }
}
