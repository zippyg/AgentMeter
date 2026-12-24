@testable import CodexBarCore
import Foundation
import SQLite3
import Testing
@testable import AgentMeter

struct LiveAgentCountTests {
    @Test
    func addsAgentsOnOtherMachinesAndMarksASilentOne() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let json = """
        [{"name": "N4", "at": 1000, "agents": {"claudeAgent": [7, 2], "codex": [1, 0], "unknown": [5, 5]}},
         {"name": "VPS", "at": 100, "agents": {"claudeAgent": [9, 9]}}]
        """
        try json.write(to: file, atomically: true, encoding: .utf8)
        var count = LiveAgentCount(claude: .init(sessions: 3, subagents: 1))
        count.addMachines(from: file, now: Date(timeIntervalSince1970: 1060))
        #expect(count.claude == .init(sessions: 10, subagents: 3))
        #expect(count.codex == .init(sessions: 1, subagents: 0))
        #expect(count.total == 14)
        #expect(count.machineSummary == "Mac 4 · N4 10 · VPS ?")
        #expect(count.partial)
    }

    @Test
    func isUnchangedWithoutOtherMachines() {
        var count = LiveAgentCount(claude: .init(sessions: 3, subagents: 1))
        count.addMachines(from: URL(fileURLWithPath: "/nonexistent"), now: Date())
        #expect(count == LiveAgentCount(claude: .init(sessions: 3, subagents: 1)))
        #expect(count.machineSummary == nil)
    }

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
            ('claude-thread', 'claudeAgent'), ('codex-thread', 'codex'), ('gemini-thread', 'antigravity');
        INSERT INTO orchestration_v2_projection_runs VALUES
            ('root', 'claude-thread', 'running', NULL),
            ('delegated', 'codex-thread', 'running', NULL),
            ('another-root', 'codex-thread', 'running', NULL),
            ('gemini-root', 'gemini-thread', 'running', NULL),
            ('gemini-delegated', 'gemini-thread', 'running', NULL),
            ('waiting', 'codex-thread', 'waiting', NULL),
            ('completed', 'claude-thread', 'completed', 'now');
        INSERT INTO orchestration_v2_projection_subagents VALUES
            ('codex', 'app_owned', 'delegated', 'running', NULL),
            ('codex', 'app_owned', 'waiting', 'running', NULL),
            ('claudeAgent', 'provider_native', NULL, 'running', NULL),
            ('antigravity', 'app_owned', 'gemini-delegated', 'running', NULL),
            ('antigravity', 'provider_native', NULL, 'running', NULL),
            ('codex', 'provider_native', NULL, 'completed', 'now');
        """
        try #require(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK)
        let processes = """
        1 0 /sbin/launchd
        10 1 /Applications/T3 Code.app/Contents/MacOS/T3 Code
        11 10 /opt/homebrew/bin/codex app-server
        14 1 /bin/claude --chrome-native-host
        """
        let executables = [
            11: "/opt/homebrew/Caskroom/codex/0.170.0/bin/codex",
            14: "/bin/claude",
        ]
        let count = LiveAgentCount.read(processes: processes, t3PID: 10, database: database) { executables[$0] }
        #expect(count.claude == .init(sessions: 1, subagents: 1))
        #expect(count.codex == .init(sessions: 1, subagents: 1))
        #expect(count.gemini == .init(sessions: 1, subagents: 2))
        #expect(count.total == 7)
        #expect(count.claude.summary == "1 + 1")
        #expect(count.codex.summary == "1 + 1")
        #expect(count.gemini.summary == "1 + 2")
        #expect(LiveAgentCount.Breakdown(sessions: 1, subagents: 9).summary == "1 + 9")
        #expect(LiveAgentCount.Breakdown(sessions: 1).summary == "1 + 0")
        #expect(!count.partial)
        try #require(sqlite3_exec(db, "DROP TABLE orchestration_v2_projection_runs", nil, nil, nil) == SQLITE_OK)
        let missingRuns = LiveAgentCount.read(processes: processes, t3PID: 10, database: database) { executables[$0] }
        #expect(missingRuns.partial)
        #expect(missingRuns.total == 0)
        #expect(LiveAgentCount.read(processes: processes, t3PID: 99, database: database) { executables[$0] }.partial)
    }

    @Test
    func countsGeminiLanesAndSelfRelaunches() {
        let processes = """
        1 0 /sbin/launchd
        10 1 python3 /fixture/lib/gx.py ro lane @/fixture/brief.md
        11 1 gx ro lane @/fixture/brief.md
        12 1 /fixture/bin/gx rw lane @/fixture/brief.md
        13 1 /opt/homebrew/bin/node /opt/homebrew/bin/gemini --prompt hello
        14 13 /opt/homebrew/bin/node /opt/homebrew/bin/gemini --prompt hello
        15 1 /opt/homebrew/bin/node /opt/homebrew/lib/node_modules/@google/gemini-cli/bundle/gemini.js
        16 1 /fixture/bin/gemini-helper
        17 1 /opt/homebrew/bin/node /fixture/gemini/helper.js
        18 1 python3 /fixture/lib/gx.py spend
        19 1 /fixture/Python.app/Contents/MacOS/Python /fixture/lib/gx.py ro lane @/fixture/brief.md
        """
        let executables = [
            13: "/opt/homebrew/bin/node",
            14: "/opt/homebrew/bin/node",
            15: "/opt/homebrew/bin/node",
            16: "/fixture/bin/gemini-helper",
            17: "/opt/homebrew/bin/node",
        ]
        let count = LiveAgentCount.read(
            processes: processes, t3PID: nil, database: URL(fileURLWithPath: "/nonexistent")) { executables[$0] }
        #expect(count.gemini == .init(sessions: 6, subagents: 0))
        #expect(count.total == 6)
        #expect(count.partial)
    }

    @Test(arguments: ["python3", "/fixture/Python.app/Contents/MacOS/Python"])
    func countsGXLaneAndGeminiChildOnce(interpreter: String) {
        let processes = """
        20 1 \(interpreter) /fixture/lib/gx.py ro lane @/fixture/brief.md
        21 20 /opt/homebrew/bin/node /opt/homebrew/bin/gemini -p hello
        """
        let count = LiveAgentCount.read(
            processes: processes, t3PID: nil, database: URL(fileURLWithPath: "/nonexistent")) { pid in
            pid == 21 ? "/opt/homebrew/bin/node" : nil
        }
        #expect(count.gemini == .init(sessions: 1, subagents: 0))
        #expect(count.total == 1)
    }

    @Test(arguments: ["extensions list", "mcp list", "skills list", "hooks migrate", "gemma status",
                      "-v", "-h", "--version", "--help"])
    func ignoresGeminiAdministrativeCommands(arguments: String) {
        let count = LiveAgentCount.read(
            processes: "20 1 /opt/homebrew/bin/node /opt/homebrew/bin/gemini \(arguments)",
            t3PID: nil,
            database: URL(fileURLWithPath: "/nonexistent")) { _ in "/opt/homebrew/bin/node" }
        #expect(count.total == 0)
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
        18 17 /bin/codex
        19 1 /bin/claude
        20 10 bash /bin/cx rw
        21 20 /bin/codex exec
        22 21 /bin/codex exec
        23 10 bash /bin/cx rw
        24 23 /bin/codex exec
        25 1 /Applications/Codex.app/Contents/MacOS/Codex
        26 25 /Applications/Codex.app/Contents/Resources/codex app-server --listen stdio://
        27 25 /Applications/Codex.app/Contents/Resources/codex app-server --listen stdio://
        28 1 /Applications/Codex.app/Contents/Resources/codex app-server --listen stdio://
        29 10 /bin/claude --print
        30 1 /Applications/Codex.app/Contents/MacOS/Codex
        """
        let count = LiveAgentCount.read(
            processes: processes,
            t3PID: nil,
            database: URL(fileURLWithPath: "/nonexistent"),
            claudeSessions: sessions,
            executablePath: { pid in
                if [10, 19, 29].contains(pid) { return "/bin/claude" }
                if [26, 27, 28].contains(pid) { return "/Applications/Codex.app/Contents/Resources/codex" }
                if pid == 30 { return "/Applications/Codex.app/Contents/MacOS/Codex" }
                return "/bin/codex"
            })
        #expect(count.claude == .init(sessions: 1, subagents: 1))
        #expect(count.codex == .init(sessions: 3, subagents: 5))
        #expect(count.partial)
    }

    @Test
    func countsAgentsInSanitizedMacProcessListing() {
        let claude = "/Users/fixture/bin/claude"
        let cx = "/Users/fixture/bin/cx"
        let processes = """
        1 0 /sbin/launchd
        10 1 /Applications/T3 Code (Beta).app/Contents/MacOS/T3 Code (Beta)
        11 10 /Applications/T3 Code (Beta).app/Contents/MacOS/T3 Code (Beta) --require /fixture/cache.cjs
        20 11 \(claude) --output-format stream-json
        21 11 \(claude) --output-format stream-json
        22 11 \(claude) --output-format stream-json
        23 11 \(claude) --output-format stream-json
        24 11 \(claude) --output-format stream-json
        25 11 \(claude) --output-format stream-json
        26 11 \(claude) --output-format stream-json
        27 11 \(claude) --output-format stream-json
        28 11 \(claude) --output-format=stream-json
        30 28 /bin/zsh -c fixture
        31 28 /bin/zsh -c fixture
        32 1 bash \(cx) rw lane @/fixture/brief.md
        33 30 bash \(cx) rw lane @/fixture/brief.md
        34 31 bash \(cx) rw lane @/fixture/brief.md
        35 1 /opt/homebrew/bin/python3 -I -X dev /fixture/bin/lane-pool exec --repo /fixture/repo
        36 1 /bin/zsh cx rw
        37 1 /bin/bash -e cx --flag ro
        40 32 codex exec --json
        41 33 codex exec --json
        42 34 codex exec --json
        43 35 codex exec --json
        44 36 codex exec --json
        45 37 codex exec --json
        46 1 codex
        47 40 /opt/homebrew/bin/codex-code-mode-host --listen grpc+stdio://
        48 40 codex mcp-server
        50 11 /bin/zsh -l
        51 50 \(claude)
        52 51 /bin/zsh -l
        53 52 \(claude)
        54 50 \(claude) --chrome-native-host
        55 50 /Users/fixture/bin/ChatGPT for Chrome chrome-extension://fixture/
        56 50 /bin/zsh -c echo cx rw
        57 56 codex exec
        58 20 \(claude) mcp serve
        59 50 bash /fixture/other-script cx rw
        60 59 codex exec
        """
        let count = LiveAgentCount.read(
            processes: processes,
            t3PID: nil,
            database: URL(fileURLWithPath: "/nonexistent"),
            executablePath: { pid in
                switch pid {
                case 20 ... 28, 51, 53, 54, 58: "/fixture/claude/versions/2.1.333"
                case 40 ... 46, 48, 57, 60: "/opt/homebrew/bin/codex"
                case 47: "/opt/homebrew/bin/codex-code-mode-host"
                case 55: "/Users/fixture/bin/ChatGPT for Chrome"
                default: nil
                }
            })
        #expect(count.claude == .init(sessions: 10, subagents: 1))
        #expect(count.codex == .init(sessions: 3, subagents: 6))
        #expect(count.total == 20)
        #expect(count.partial)
    }

    @Test
    func visibleT3ClaudeSessionsSupplementRunningTurns() throws {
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
        INSERT INTO orchestration_v2_projection_provider_threads VALUES ('claude-thread', 'claudeAgent');
        INSERT INTO orchestration_v2_projection_runs VALUES
            ('root', 'claude-thread', 'running', NULL), ('child', 'claude-thread', 'running', NULL);
        INSERT INTO orchestration_v2_projection_subagents VALUES
            ('claudeAgent', 'app_owned', 'child', 'running', NULL),
            ('claudeAgent', 'provider_native', NULL, 'running', NULL);
        """
        try #require(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK)
        let processes = """
        10 1 /Applications/T3 Code.app/Contents/MacOS/T3 Code
        11 10 /bin/claude --output-format stream-json
        12 10 /bin/claude --output-format stream-json
        13 10 /bin/claude --output-format stream-json
        """
        let count = LiveAgentCount.read(processes: processes, t3PID: 10, database: database) { _ in "/bin/claude" }
        #expect(count.claude == .init(sessions: 2, subagents: 2))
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

extension LiveAgentCountTests {
    @Test
    func auditFileWritesWhileDebugFileLoggingIsDisabled() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("AgentMeter.log")
        let sink = FileLogSink()
        sink.setEnabled(false, fileURL: file)
        sink.write("ordinary debug line\n")
        sink.write("agent census line\n", audit: true)
        _ = sink.currentURL()
        #expect(try String(contentsOf: file, encoding: .utf8) == "agent census line\n")
    }

    @Test
    func auditFileResetsAtSizeLimitWhileOpen() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("AgentMeter.log")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data().write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        let limit: UInt64 = 10 * 1024 * 1024
        try handle.truncate(atOffset: limit - 1)
        try handle.close()

        let sink = FileLogSink()
        sink.setEnabled(true, fileURL: file)
        sink.write("x", audit: true)
        _ = sink.currentURL()
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.size] as? NSNumber)?.uint64Value == limit)

        sink.write("latest\n", audit: true)
        _ = sink.currentURL()
        #expect(try String(contentsOf: file, encoding: .utf8) == "latest\n")
    }

    @Test
    func phoneSnapshotEncodesLiveDetailsAndExpiresWorkSeats() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let raw = #"""
        {"mode":"work","active_account":2,"updated_at":1800000000,"next_seat":3,
         "work_seats":[{"account":2,"role":"active","five_hour":30,"weekly":46,"resets":{"five_hour":1800003600}},
                       {"account":3,"role":"next","weekly":12}],
         "last_switch":{"at":1799999999.25,"decision":"work-handoff","from":1,"to":2,"windows":["fiveHour"]}}
        """#
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let mode = try decoder.decode(UsagePoolPresentation.ClaudeMode.self, from: Data(raw.utf8))
        func provider(_ slot: Int, label: String, active: Bool = false) -> AgentMeterPhoneProvider {
            .init(id: "claude:cswap:\(slot)", displayName: "Claude", providerID: "claude", isActiveCLI: active,
                  accountLabel: label, windows: [], source: .init(confidence: .local, label: "fixture"), status: .ok,
                  updatedAt: now, staleAfter: nil)
        }
        var snapshot = AgentMeterPhoneSnapshot(generatedAt: now, providers: [
            provider(1, label: "login@example.invalid", active: true), provider(2, label: "Work-1"),
            provider(3, label: "Work-2"),
        ])
        let count = LiveAgentCount(
            claude: .init(sessions: 1, subagents: 2), gemini: .init(sessions: 2, subagents: 1), partial: true)
        snapshot.updateLiveDetails(count: count, mode: mode, now: now)
        #expect(snapshot.workSeats == nil)
        snapshot.updateLiveDetails(count: count, mode: mode, now: now, activeClaudeID: "claude:cswap:2")
        #expect(snapshot.providers.first { $0.isActiveCLI == true }?.id == "claude:cswap:2")
        #expect(snapshot.agents?.claude == .init(sessions: 1, subagents: 2))
        #expect(snapshot.agents?.gemini == .init(sessions: 2, subagents: 1))
        #expect(snapshot.agents?.claude.summary == "1 + 2")
        #expect(snapshot.agents?.codex.summary == "0 + 0")
        #expect(snapshot.agents?.gemini.summary == "2 + 1")
        #expect(snapshot.agents?.total == 6)
        #expect(snapshot.agents?.partial == true)
        #expect(snapshot.workSeats?.map(\.name) == ["Work-1", "Work-2"])
        #expect(snapshot.workSeats?.first?.fiveHourReset == now.addingTimeInterval(3600))
        #expect(snapshot.nextSeat == 3)
        #expect(snapshot.lastSwitch?.from == "Login 1")
        #expect(snapshot.lastSwitch?.to == "Work-1")
        #expect(snapshot.lastSwitch?.reason == "Work seat reached its 5-hour allowance")
        let encoded = try AgentMeterPhoneSnapshotStore.encoder.encode(snapshot)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("@"))
        #expect(!AgentMeterPhoneSnapshotStore.containsSensitiveMaterial(encoded))
        #expect(try AgentMeterPhoneSnapshotStore.decoder.decode(AgentMeterPhoneSnapshot.self, from: encoded) == snapshot)
        let json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let agents = try #require(json["agentCount"] as? [String: Any])
        let claude = try #require(agents["claude"] as? [String: Int])
        #expect(claude == ["sessions": 1, "subagents": 2])
        #expect(json["agents"] == nil)
        snapshot.updateLiveDetails(count: nil, mode: mode, now: now.addingTimeInterval(900))
        #expect(snapshot.agents == nil)
        #expect(snapshot.workSeats == nil)
        #expect(snapshot.nextSeat == nil)
        #expect(snapshot.lastSwitch?.at == 1_799_999_999.25)

        let beforeAgents = #"{"generatedAt":"2027-01-15T08:00:00Z","providers":[]}"#
        let empty = try AgentMeterPhoneSnapshotStore.decoder.decode(
            AgentMeterPhoneSnapshot.self, from: Data(beforeAgents.utf8))
        #expect(empty.agents == nil)
        let old = #"""
        {"generatedAt":"2027-01-15T08:00:00Z","providers":[],"agentCount":{
            "claude":{"sessions":1,"subagents":2},"codex":{"sessions":3,"subagents":4},"partial":true}}
        """#
        let legacy = try AgentMeterPhoneSnapshotStore.decoder.decode(AgentMeterPhoneSnapshot.self, from: Data(old.utf8))
        #expect(legacy.agents?.gemini == .init(sessions: 0, subagents: 0))
        #expect(legacy.agents?.total == 10)
        #expect(legacy.workSeats == nil)
        #expect(legacy.nextSeat == nil)
        #expect(legacy.lastSwitch == nil)
    }

    @Test
    func inProcessHostProcessScanIncludesCurrentProcessWithoutSubprocess() throws {
        let currentPID = Int(ProcessInfo.processInfo.processIdentifier)
        let processes = try #require(LiveAgentCount.readHostProcessesInProcess(t3PID: currentPID))
        let current = try #require(processes.first { $0.pid == currentPID })
        #expect(current.parent > 0)
        #expect(!current.command.isEmpty)
    }

    @Test
    func inProcessHostProcessScanPreservesDashWrapperArgumentsForSubagentAncestry() throws {
        let base: URL = if let tmp = ProcessInfo.processInfo.environment["TMPDIR"], !tmp.isEmpty {
            URL(fileURLWithPath: tmp, isDirectory: true)
        } else {
            FileManager.default.temporaryDirectory
        }
        let dir = base.appendingPathComponent("live-agents-dash-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let wrapper = dir.appendingPathComponent("cx")
        try "sleep 10\n".write(to: wrapper, atomically: true, encoding: .utf8)

        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/dash")
        child.arguments = [wrapper.path, "ro"]
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        defer {
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
        }

        let childPID = Int(child.processIdentifier)
        #expect(LiveAgentCount.hostProcessSysctlSelector == KERN_PROC_RUID)
        let processes = try #require(LiveAgentCount.readHostProcessesInProcess())
        let found = try #require(processes.first { $0.pid == childPID })
        #expect(found.command.contains("cx ro"))

        let synthetic = """
        \(found.pid) \(found.parent) \(found.command)
        999991 \(found.pid) codex exec --json
        """
        let count = LiveAgentCount.read(
            processes: synthetic,
            t3PID: nil,
            database: URL(fileURLWithPath: "/nonexistent"),
            executablePath: { $0 == 999991 ? "/opt/homebrew/bin/codex" : nil })
        #expect(count.codex == .init(sessions: 0, subagents: 1))
    }

    @Test
    func consolidatedClaudeSwapWatcherReportsChangedFileNames() async throws {
        let base: URL = if let tmp = ProcessInfo.processInfo.environment["TMPDIR"], !tmp.isEmpty {
            URL(fileURLWithPath: tmp, isDirectory: true)
        } else {
            FileManager.default.temporaryDirectory
        }
        let dir = base.appendingPathComponent("cswap-watch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try Data("{}".utf8).write(to: dir.appendingPathComponent("sequence.json"))
        try Data("{}".utf8).write(to: dir.appendingPathComponent("umbrella-mode.json"))

        final class Collector: @unchecked Sendable {
            private let lock = NSLock()
            var events: [Set<String>] = []
            func append(_ files: Set<String>) { self.lock.withLock { self.events.append(files) } }
            func snapshot() -> [Set<String>] { self.lock.withLock { self.events } }
        }
        let collector = Collector()
        let watcher = ClaudeSwapStateWatcher(
            directory: dir,
            relatedFiles: ["umbrella.json", "umbrella-state.json", "umbrella-mode.json"],
            onChangedFiles: { collector.append($0) })
        defer { withExtendedLifetime(watcher) {} }

        try await Task.sleep(for: .milliseconds(100))
        try Data(#"{"mode":"work"}"#.utf8).write(to: dir.appendingPathComponent("umbrella-mode.json"))

        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, collector.snapshot().isEmpty {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(collector.snapshot().contains { $0.contains("umbrella-mode.json") && !$0.contains("sequence.json") })
    }
}
