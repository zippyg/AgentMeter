import Foundation
import Testing
@testable import AgentMeter

struct CodexPromotionCredentialWriterTests {
    @Test(arguments: [false, true])
    func `staging is private before writing and replacement preserves open readers`(existing: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        let url = root.appendingPathComponent("auth.json")
        let original = Data("original-synthetic".utf8)
        let replacement = Data("replacement-synthetic".utf8)
        if existing { try original.write(to: url) }
        let reader = existing ? try FileHandle(forReadingFrom: url) : nil
        defer { try? reader?.close() }
        let inspectEmpty: @Sendable (URL) throws -> Void = { (staged: URL) throws in
            let directory = staged.deletingLastPathComponent()
            #expect(directory.path != root.path)
            #expect(directory.deletingLastPathComponent().path == root.path)
            #expect(try Self.mode(directory) == 0o700)
            #expect(try Self.mode(staged) == 0o600)
            #expect(try Data(contentsOf: staged).isEmpty)
        }
        let inspectWritten: @Sendable (URL) throws -> Void = { staged in
            let stagedData = try Data(contentsOf: staged)
            #expect(stagedData == replacement)
            if existing {
                let destinationData = try Data(contentsOf: url)
                #expect(destinationData == original)
            } else {
                #expect(!FileManager.default.fileExists(atPath: url.path))
            }
        }
        try CodexPromotionCredentialWriter.$beforeWriteForTesting.withValue(inspectEmpty) {
            try CodexPromotionCredentialWriter.$beforePublishForTesting.withValue(inspectWritten) {
                try DefaultCodexLiveAuthSwapper().swapLiveAuthData(replacement, liveHomeURL: root)
            }
        }
        #expect(try Data(contentsOf: url) == replacement)
        #expect(try Self.mode(url) == 0o600)
        #expect(try Self.mode(root) == 0o755)
        if let reader { #expect(try reader.readToEnd() == original) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["auth.json"])
    }

    @Test(arguments: [false, true])
    func `failed write or publication preserves destination and cleans staging`(beforeWrite: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("auth.json")
        let original = Data("original-synthetic".utf8)
        try original.write(to: url)
        let fail: @Sendable (URL) throws -> Void = { _ in throw CancellationError() }
        CodexPromotionCredentialWriter.$beforeWriteForTesting.withValue(beforeWrite ? fail : nil) {
            CodexPromotionCredentialWriter.$beforePublishForTesting.withValue(beforeWrite ? nil : fail) {
                #expect(throws: CancellationError.self) {
                    try CodexPromotionCredentialWriter.writePrivate(Data("replacement".utf8), to: url)
                }
            }
        }
        #expect(try Data(contentsOf: url) == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["auth.json"])
    }

    private static func mode(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try #require(attributes[.posixPermissions] as? NSNumber).intValue & 0o777
    }
}
