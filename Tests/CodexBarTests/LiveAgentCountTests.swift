import Foundation
import SQLite3
import Testing
@testable import AgentMeter

struct LiveAgentCountTests {
    @Test
    func countsActiveRunsByDriverAndOwnership() throws {
        let database = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: database) }
        var db: OpaquePointer?
        try #require(sqlite3_open(database.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let schema = """
        CREATE TABLE orchestration_v2_projection_runs
            (thread_id TEXT, provider_thread_id TEXT, status TEXT, completed_at TEXT);
        CREATE TABLE orchestration_v2_projection_provider_threads
            (provider_thread_id TEXT, driver TEXT);
        CREATE TABLE orchestration_v2_projection_subagents
            (driver TEXT, origin TEXT, child_thread_id TEXT, status TEXT, completed_at TEXT);
        INSERT INTO orchestration_v2_projection_provider_threads VALUES
            ('claude-thread', 'claudeAgent'), ('codex-thread', 'codex');
        INSERT INTO orchestration_v2_projection_runs VALUES
            ('root', 'claude-thread', 'running', NULL),
            ('delegated', 'codex-thread', 'running', NULL),
            ('another-root', 'codex-thread', 'running', NULL),
            ('waiting', 'codex-thread', 'waiting', NULL),
            ('completed', 'claude-thread', 'completed', 'now');
        INSERT INTO orchestration_v2_projection_subagents VALUES
            ('codex', 'app_owned', 'delegated', 'running', NULL),
            ('codex', 'app_owned', 'waiting', 'running', NULL),
            ('claudeAgent', 'provider_native', NULL, 'running', NULL),
            ('codex', 'provider_native', NULL, 'completed', 'now');
        """
        try #require(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK)
        let processes = """
        1 0 /sbin/launchd
        10 1 /Applications/T3 Code.app/Contents/MacOS/T3 Code
        11 10 /opt/homebrew/bin/codex app-server
        12 10 /bin/claude --resume abc
        13 10 /bin/claude --resume def
        14 1 /bin/claude --chrome-native-host
        """
        let executables = [
            11: "/opt/homebrew/Caskroom/codex/0.170.0/bin/codex",
            12: "/bin/claude",
            13: "/bin/claude",
            14: "/bin/claude",
        ]
        let count = LiveAgentCount.read(processes: processes, t3PID: 10, database: database) { executables[$0] }
        #expect(count.claude == .init(sessions: 1, subagents: 1))
        #expect(count.codex == .init(sessions: 1, subagents: 1))
        #expect(count.total == 4)
        #expect(count.claude.summary == "2 · 1 top · 1 sub")
        #expect(count.codex.summary == "2 · 1 top · 1 sub")
        #expect(LiveAgentCount.Breakdown(sessions: 1, subagents: 9).summary == "10 · 1 top · 9 sub")
        #expect(!count.partial)
        #expect(LiveAgentCount.read(processes: processes, t3PID: 99, database: database) { executables[$0] }.partial)
    }

    @Test
    func externalRuntimesArePartialAndNestedPIDsAreChildren() throws {
        let sessions = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: sessions) }
        try Data(#"{"pid":19,"status":"idle"}"#.utf8).write(to: sessions.appendingPathComponent("19.json"))
        let processes = """
        1 0 /sbin/launchd
        10 1 /bin/claude --print
        11 10 /bin/bash
        12 11 /bin/codex exec
        13 1 /bin/codex app-server
        14 1 /bin/codex mcp list
        15 1 bash /bin/cx ro
        16 15 /bin/codex exec
        17 1 /bin/bash
        18 17 /bin/codex exec
        19 1 /bin/claude
        """
        let count = LiveAgentCount.read(
            processes: processes,
            t3PID: nil,
            database: URL(fileURLWithPath: "/nonexistent"),
            cxOwners: [15, 17],
            claudeSessions: sessions,
            executablePath: { [10, 19].contains($0) ? "/bin/claude" : "/bin/codex" })
        #expect(count.claude == .init(sessions: 1, subagents: 0))
        #expect(count.codex == .init(sessions: 1, subagents: 2))
        #expect(count.partial)
    }

    @Test
    func excludesInterpretersTemporaryExecutablesAndProviderHelpers() {
        let python = "/Library/Frameworks/Python.framework/Versions/3.11/Resources/Python.app/Contents/MacOS/Python"
        let fake = "/private/var/folders/gt/hash/T/pool-proof-ppctm9ih/bin/codex"
        let codex = "/opt/homebrew/Caskroom/codex/0.170.0/bin/codex"
        let claude = "/Users/test/.local/share/claude/versions/2.1.333"
        let processes = """
        1 0 /sbin/launchd
        10 1 codex exec --json
        11 1 /opt/homebrew/bin/codex app-server
        12 1 \(python) /Users/test/scripts/lane-pool exec --repo /Users/test/repo
        13 12 \(python) \(fake) exec --json
        14 12 \(fake) exec --json
        15 12 codex exec --json
        16 12 codex exec --json
        17 12 /tmp/pool-proof-copy/bin/codex exec --json
        18 12 codex exec --json
        20 1 /Users/test/.local/bin/claude --print
        21 20 /Users/test/.local/bin/claude --chrome-native-host
        22 20 /Users/test/.local/bin/claude mcp list
        23 20 /opt/homebrew/bin/node /Users/test/mcp/claude
        24 20 /bin/bash /Users/test/.claude/hooks/claude
        25 20 claude --print
        """
        let executables = [
            10: codex, 11: codex, 12: python, 13: python, 14: python, 15: fake, 16: python, 17: codex,
            20: claude, 21: claude, 22: claude, 23: "/opt/homebrew/bin/node", 24: "/bin/bash", 25: "/bin/bash",
        ]
        let count = LiveAgentCount.read(
            processes: processes,
            t3PID: nil,
            database: URL(fileURLWithPath: "/nonexistent"),
            executablePath: { executables[$0] })
        #expect(count.claude == .init(sessions: 1, subagents: 0))
        #expect(count.codex == .init(sessions: 1, subagents: 0))
    }
}
