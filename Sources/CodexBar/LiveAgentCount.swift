import CodexBarCore
import Darwin
import Foundation
import SQLite3

struct LiveAgentCount: Equatable, Sendable {
    struct Breakdown: Equatable, Sendable {
        var sessions = 0
        var subagents = 0

        var total: Int { self.sessions + self.subagents }

        var summary: String {
            "\(self.sessions.formatted()) + \(self.subagents.formatted())"
        }
    }

    var claude = Breakdown()
    var codex = Breakdown()
    var gemini = Breakdown()
    var partial = false
    /// Agents on the other machines, already included in the counts above.
    var elsewhere: [Machine] = []

    struct Machine: Equatable, Sendable {
        let name: String
        /// Nil when the machine has not answered lately; it then adds nothing.
        let total: Int?
    }

    /// "Mac 15 · N4 9", or nil when no other machine is set up.
    var machineSummary: String? {
        guard !self.elsewhere.isEmpty else { return nil }
        let here = self.total - self.elsewhere.compactMap(\.total).reduce(0, +)
        return (["Mac \(here)"] + self.elsewhere.map { "\($0.name) \($0.total.map(String.init) ?? "?")" })
            .joined(separator: " · ")
    }

    var total: Int {
        self.claude.total + self.codex.total + self.gemini.total
    }

    private final class Audit: @unchecked Sendable {
        private let lock = NSLock()
        private var previous: LiveAgentCount?
        private var hasRead = false

        func record(_ count: LiveAgentCount?) {
            self.lock.withLock {
                guard !self.hasRead || count != self.previous else { return }
                self.hasRead = true
                self.previous = count
                guard let count else {
                    CodexBarLog.recordAgentCount("Agent count unavailable")
                    return
                }
                CodexBarLog.recordAgentCount(
                    "Agent count total=\(count.total) Claude sessions=\(count.claude.sessions) " +
                        "subagents=\(count.claude.subagents) Codex sessions=\(count.codex.sessions) " +
                        "subagents=\(count.codex.subagents) Gemini sessions=\(count.gemini.sessions) " +
                        "subagents=\(count.gemini.subagents) observed=\(count.partial)")
            }
        }
    }

    private static let audit = Audit()

    private enum Engine {
        case claude
        case codex
        case gemini

        init?(driver: String) {
            switch driver {
            case "claudeAgent": self = .claude
            case "codex": self = .codex
            case "antigravity": self = .gemini
            default: return nil
            }
        }
    }

    private mutating func add(_ count: Int, engine: Engine, child: Bool) {
        let breakdown: WritableKeyPath<Self, Breakdown> = switch engine {
        case .claude: \Self.claude
        case .codex: \Self.codex
        case .gemini: \Self.gemini
        }
        if child {
            self[keyPath: breakdown].subagents += count
        } else {
            self[keyPath: breakdown].sessions += count
        }
    }

    private struct HostProcess {
        let pid: Int
        let parent: Int
        let command: String

        var words: [Substring] {
            self.command.split(whereSeparator: \.isWhitespace)
        }

        var isT3App: Bool {
            self.command.contains("/T3 Code.app/Contents/") ||
                self.command.contains("/T3 Code (Beta).app/Contents/")
        }

        var launchesCodexLane: Bool {
            func isWrapper(_ command: ArraySlice<Substring>) -> Bool {
                let mode = command.dropFirst().first { !$0.hasPrefix("-") }
                switch command.first?.split(separator: "/").last {
                case "cx": return mode == "ro" || mode == "rw"
                case "lane-pool": return mode == "exec"
                default: return false
                }
            }
            let words = self.words
            if isWrapper(words[...]) { return true }
            // A script can follow interpreter options and their values in ps output.
            let arguments = words.dropFirst()
            var optionMayTakeValue = false
            for index in arguments.indices {
                let word = arguments[index]
                if word == "-c" { break }
                if isWrapper(arguments[index...]) { return true }
                if !word.hasPrefix("-"), !optionMayTakeValue { break }
                optionMayTakeValue = word.hasPrefix("-") && !word.contains("=")
            }
            return false
        }
    }

    private static func launchesGXLane(_ words: [Substring]) -> Bool {
        var command = words[...]
        switch command.first?.split(separator: "/").last {
        case "bash", "zsh", "sh":
            command = command.dropFirst()
        case let interpreter? where interpreter.lowercased().hasPrefix("python"):
            command = command.dropFirst()
        default:
            break
        }
        let script = command.first?.split(separator: "/").last
        let mode = command.dropFirst().first
        return (script == "gx" || script == "gx.py") && (mode == "ro" || mode == "rw")
    }

    private static func executableEngine(_ path: String) -> Engine? {
        let components = path.split(separator: "/")
        switch components.last {
        case "codex", "codex-aarch64-apple-darwin", "codex-x86_64-apple-darwin":
            return .codex
        case "claude":
            return .claude
        case "gemini":
            return .gemini
        case let version? where components.dropLast().suffix(2).elementsEqual(["claude", "versions"]):
            let numbers = version.split(separator: ".", omittingEmptySubsequences: false)
            return numbers.count == 3 && numbers.allSatisfy { Int($0) != nil } ? .claude : nil
        default:
            return nil
        }
    }

    private static func isTemporaryExecutable(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let components = (path as NSString).standardizingPath.split(separator: "/")
        let location = components.first == "private" ? components.dropFirst() : components[...]
        return location.first == "tmp" ||
            (location.starts(with: ["var", "folders"]) && location.dropFirst(4).first == "T")
    }

    private static func executablePath(pid: Int) -> String? {
        // Darwin defines PROC_PIDPATHINFO_MAXSIZE as 4 * MAXPATHLEN.
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid_t(pid), &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return buffer.withUnsafeBytes { bytes in
            String(bytes: bytes.prefix(Int(length)).prefix { $0 != 0 }, encoding: .utf8)
        }
    }

    static func read() -> Self? {
        var count = self.readHost()
        let home = FileManager.default.homeDirectoryForCurrentUser
        count?.addMachines(from: home.appendingPathComponent(self.machinesFile), now: Date())
        self.audit.record(count)
        return count
    }

    /// Written every minute by agent-os `ops/fleet-agents`, which asks each machine's T3.
    static let machinesFile = "Library/Application Support/com.zain.agentmeter/remote-agents.json"
    static let machinesMaximumAge: TimeInterval = 300

    mutating func addMachines(from file: URL, now: Date) {
        struct Reading: Decodable {
            let name: String
            let at: Double
            /// T3 driver, then [sessions, subagents].
            let agents: [String: [Int]]
        }
        guard let data = try? Data(contentsOf: file),
              let readings = try? JSONDecoder().decode([Reading].self, from: data) else { return }
        for reading in readings {
            let age = now.timeIntervalSince1970 - reading.at
            guard age < Self.machinesMaximumAge else {
                self.elsewhere.append(Machine(name: reading.name, total: nil))
                self.partial = true
                continue
            }
            var total = 0
            for (driver, counts) in reading.agents {
                guard let engine = Engine(driver: driver), counts.count == 2, counts.allSatisfy({ $0 >= 0 }) else { continue }
                self.add(counts[0], engine: engine, child: false)
                self.add(counts[1], engine: engine, child: true)
                total += counts[0] + counts[1]
            }
            self.elsewhere.append(Machine(name: reading.name, total: total))
        }
    }

    private static func readHost() -> Self? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let t3Data = home.appendingPathComponent(".t3/userdata", isDirectory: true)
        struct Runtime: Decodable {
            let pid: Int
        }
        let runtime = try? JSONDecoder().decode(
            Runtime.self,
            from: Data(contentsOf: t3Data.appendingPathComponent("server-runtime.json")))
        guard let hostProcesses = self.readHostProcessesInProcess(t3PID: runtime?.pid) else { return nil }
        return self.read(
            hostProcesses: hostProcesses,
            t3PID: runtime?.pid,
            database: t3Data.appendingPathComponent("statev2.sqlite"),
            claudeSessions: home.appendingPathComponent(".claude/sessions"),
            executablePath: self.executablePath)
    }

    /// Darwin sysctl selector matching `ps -U` (real UID).
    static let hostProcessSysctlSelector: Int32 = KERN_PROC_RUID

    /// Reads the current user's process table directly via Darwin `sysctl(KERN_PROC_RUID)` and
    /// `sysctl(KERN_PROCARGS2)`, avoiding spawning `/bin/ps` subprocesses while preserving full
    /// command lines for every process (including non-standard shell wrappers like `dash`).
    static func readHostProcessesInProcess(t3PID _: Int? = nil) -> [(pid: Int, parent: Int, command: String)]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, Self.hostProcessSysctlSelector, Int32(getuid())]
        var byteSize: size_t = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &byteSize, nil, 0) == 0, byteSize > 0 else {
            return nil
        }

        let stride = MemoryLayout<kinfo_proc>.stride
        let capacity = (byteSize / stride) + 32
        var rawBuffer = [kinfo_proc](repeating: kinfo_proc(), count: capacity)
        var actualSize = capacity * stride
        guard rawBuffer.withUnsafeMutableBytes({ ptr in
            sysctl(&mib, UInt32(mib.count), ptr.baseAddress, &actualSize, nil, 0)
        }) == 0 else {
            return nil
        }

        let procCount = actualSize / stride
        var argMax: Int32 = 0
        var argMaxSize = MemoryLayout<Int32>.size
        var argMaxMib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        let maxArgBytes: Int = if sysctl(&argMaxMib, 2, &argMax, &argMaxSize, nil, 0) == 0, argMax > 0 {
            min(Int(argMax), 256 * 1024)
        } else {
            64 * 1024
        }
        var argsBuffer = [UInt8](repeating: 0, count: maxArgBytes)

        var result: [(pid: Int, parent: Int, command: String)] = []
        result.reserveCapacity(procCount)
        for index in 0..<procCount {
            let proc = rawBuffer[index]
            let pid = proc.kp_proc.p_pid
            guard pid > 0 else { continue }
            let parent = Int(proc.kp_eproc.e_ppid)
            let command = self.commandLine(pid: pid, buffer: &argsBuffer) ?? self.processCommName(proc.kp_proc)
            guard !command.isEmpty else { continue }
            result.append((pid: Int(pid), parent: parent, command: command))
        }
        return result
    }

    private static func commandLine(pid: pid_t, buffer: inout [UInt8]) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = buffer.count
        let status = buffer.withUnsafeMutableBytes { ptr in
            sysctl(&mib, 3, ptr.baseAddress, &size, nil, 0)
        }
        guard status == 0, size >= MemoryLayout<Int32>.size else { return nil }

        let argc: Int32 = buffer.withUnsafeBytes { ptr in
            ptr.loadUnaligned(as: Int32.self)
        }
        guard argc > 0, argc <= 4096 else { return nil }

        var cursor = MemoryLayout<Int32>.size
        // Skip exec_path (NUL-terminated) and trailing NUL alignment padding.
        while cursor < size, buffer[cursor] != 0 { cursor += 1 }
        while cursor < size, buffer[cursor] == 0 { cursor += 1 }
        guard cursor < size else { return nil }

        var parts: [String] = []
        parts.reserveCapacity(Int(argc))
        var remaining = Int(argc)
        while remaining > 0, cursor < size {
            let argStart = cursor
            while cursor < size, buffer[cursor] != 0 { cursor += 1 }
            let slice = buffer[argStart..<cursor]
            if let arg = String(bytes: slice, encoding: .utf8) {
                parts.append(arg)
            } else {
                parts.append(String(decoding: slice, as: UTF8.self))
            }
            remaining -= 1
            cursor += 1 // skip NUL terminator
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " ")
    }

    private static func processCommName(_ proc: extern_proc) -> String {
        withUnsafeBytes(of: proc.p_comm) { raw in
            let bytes = raw.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    static func read(
        processes: String,
        t3PID: Int?,
        database: URL,
        claudeSessions: URL? = nil,
        executablePath: (Int) -> String?) -> Self
    {
        let parsed = processes.split(whereSeparator: \.isNewline).compactMap { line -> (pid: Int, parent: Int, command: String)? in
            let fields = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            guard fields.count == 3, let pid = Int(fields[0]), let parent = Int(fields[1]) else { return nil }
            return (pid: pid, parent: parent, command: String(fields[2]))
        }
        return self.read(
            hostProcesses: parsed,
            t3PID: t3PID,
            database: database,
            claudeSessions: claudeSessions,
            executablePath: executablePath)
    }

    private static func read(
        hostProcesses rawProcesses: [(pid: Int, parent: Int, command: String)],
        t3PID: Int?,
        database: URL,
        claudeSessions: URL? = nil,
        executablePath: (Int) -> String?) -> Self
    {
        let hostProcesses = rawProcesses.map { HostProcess(pid: $0.pid, parent: $0.parent, command: $0.command) }
        let byPID = Dictionary(hostProcesses.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let verifiedServer = t3PID.flatMap { pid -> Int? in
            guard let command = byPID[pid]?.command,
                  command.contains("/T3 Code") || command.contains("/t3code") else { return nil }
            return pid
        }
        func isT3(_ process: HostProcess) -> Bool {
            process.pid == verifiedServer || process.isT3App
        }

        let t3 = verifiedServer == nil ? nil : self.readT3(database: database)
        var count = t3?.count ?? Self(partial: verifiedServer != nil)
        var sessions: [Int: Engine] = [:]
        var codexApps: Set<Int> = []
        var gxLanes: Set<Int> = []
        for process in hostProcesses {
            let words = process.words
            let codexAppExecutable = "/Codex.app/Contents/MacOS/Codex"
            if process.command.contains(codexAppExecutable),
               executablePath(process.pid)?.hasSuffix(codexAppExecutable) == true,
               codexApps.insert(process.pid).inserted
            {
                count.add(1, engine: .codex, child: false)
                count.partial = true
            }
            if self.launchesGXLane(words) {
                gxLanes.insert(process.pid)
                sessions[process.pid] = .gemini
                continue
            }
            // The npm CLI runs under Node, with the entry point as its first argument.
            let node = words.first?.split(separator: "/").last == "node"
            let entry = words.dropFirst().first
            let geminiScript = node && (entry?.split(separator: "/").last == "gemini" ||
                entry?.hasSuffix("/@google/gemini-cli/bundle/gemini.js") == true)
            // A script can look like an agent in ps while its executable is Python or a shell.
            guard let argv0 = words.first.map(String.init),
                  let engine = geminiScript ? .gemini : self.executableEngine(argv0),
                  !self.isTemporaryExecutable(argv0) else { continue }
            let args = words.dropFirst(geminiScript ? 2 : 1)
            if args.contains("--chrome-native-host") { continue }
            guard let path = executablePath(process.pid) else {
                count.partial = true
                continue
            }
            let matchesExecutable = geminiScript ? path.split(separator: "/").last == "node" :
                self.executableEngine(path) == engine
            guard matchesExecutable, !self.isTemporaryExecutable(path) else { continue }

            if engine == .codex, args.first == "app-server" {
                // T3 supplies thread and subagent counts for its app servers through SQLite.
                if Self.ancestors(of: process, in: byPID).contains(where: isT3) {
                    count.partial = count.partial || t3 == nil
                    continue
                }
                count.partial = true
                // Desktop app servers can multiplex threads. Count the visible app session once.
                if let bundle = path.range(of: "/Codex.app/Contents/"),
                   let app = byPID[process.parent],
                   app.command.hasPrefix(path[..<bundle.upperBound] + "MacOS/"),
                   codexApps.insert(app.pid).inserted
                {
                    count.add(1, engine: .codex, child: false)
                }
                continue
            }
            // Standalone engines can host subagents in process. Mark that work as partial.
            let first = args.first ?? ""
            guard !args.contains("--version"), !args.contains("--help") else { continue }
            if engine == .gemini {
                let geminiCommands: [Substring] = ["extensions", "mcp", "skills", "hooks", "gemma"]
                guard !geminiCommands.contains(first), !args.contains("-v"), !args.contains("-h") else { continue }
                sessions[process.pid] = .gemini
                continue
            }
            let claudeCommands: [Substring] = ["auth", "agents", "doctor", "mcp", "plugin", "setup-token", "update"]
            let codexSessions: [Substring] = ["exec", "e", "resume", "fork", "review"]
            let session = first.isEmpty || first.hasPrefix("-") ||
                (engine == .claude && !claudeCommands.contains(first)) ||
                (engine == .codex && codexSessions.contains(first))
            if session { sessions[process.pid] = engine }
        }
        var t3ClaudeSessions = 0
        for process in hostProcesses {
            guard let engine = sessions[process.pid] else { continue }
            let ancestors = Self.ancestors(of: process, in: byPID)
            if engine == .gemini, !gxLanes.contains(process.pid) {
                // gx owns its CLI process, and a Gemini CLI can relaunch itself under Node.
                let nearestSession = ancestors.lazy.compactMap { sessions[$0.pid] }.first
                if nearestSession == .gemini || ancestors.contains(where: { gxLanes.contains($0.pid) }) { continue }
            }
            let args = process.words.dropFirst()
            let wrapped = engine == .codex && (args.first == "exec" || args.first == "e") &&
                ancestors.contains(where: \.launchesCodexLane)
            let inT3 = ancestors.contains(where: isT3)
            let child = wrapped || ancestors.contains { ancestor in
                if inT3, engine == .claude { return sessions[ancestor.pid] == .claude }
                return sessions[ancestor.pid] != nil
            }
            if inT3, !child, engine == .claude,
               args.contains("--output-format=stream-json") ||
               zip(args, args.dropFirst()).contains(where: { $0 == "--output-format" && $1 == "stream-json" })
            {
                t3ClaudeSessions += 1
                continue
            }
            count.partial = true
            if !inT3, engine == .claude, let claudeSessions,
               let status = self.claudeStatus(pid: process.pid, in: claudeSessions), status != "busy"
            {
                continue
            }
            count.add(1, engine: engine, child: child)
        }
        // Live T3 Claude workers include sessions between turns. Use a floor because the
        // database already counts running workers, including app-owned Claude children.
        let runningT3Claude = (t3?.count.claude.sessions ?? 0) + (t3?.appOwnedClaude ?? 0)
        let additionalT3Claude = max(0, t3ClaudeSessions - runningT3Claude)
        count.claude.sessions += additionalT3Claude
        count.partial = count.partial || additionalT3Claude > 0
        return count
    }

    private static func ancestors(of process: HostProcess, in byPID: [Int: HostProcess]) -> [HostProcess] {
        var result: [HostProcess] = []
        var seen: Set<Int> = [process.pid]
        var parent = process.parent
        while parent > 1, let ancestor = byPID[parent], seen.insert(parent).inserted {
            result.append(ancestor)
            parent = ancestor.parent
        }
        return result
    }

    private static func claudeStatus(pid: Int, in directory: URL) -> String? {
        struct Session: Decodable {
            let pid: Int
            let status: String
        }
        let path = directory.appendingPathComponent("\(pid).json")
        guard let data = try? Data(contentsOf: path),
              let session = try? JSONDecoder().decode(Session.self, from: data),
              session.pid == pid, ["busy", "idle", "shell", "waiting"].contains(session.status)
        else { return nil }
        return session.status
    }

    private static func readT3(database: URL) -> (count: Self, appOwnedClaude: Int)? {
        var db: OpaquePointer?
        let opened = sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(db) }
        guard opened == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(db, 150)

        let sql = """
        WITH live AS (
            SELECT p.driver, EXISTS (
                SELECT 1 FROM orchestration_v2_projection_subagents s
                WHERE s.origin = 'app_owned' AND s.child_thread_id = r.thread_id
            ) AS ownership
            FROM orchestration_v2_projection_runs r
            JOIN orchestration_v2_projection_provider_threads p ON p.provider_thread_id = r.provider_thread_id
            WHERE r.status = 'running' AND r.completed_at IS NULL
            UNION ALL
            SELECT driver, 2 FROM orchestration_v2_projection_subagents
            WHERE status = 'running' AND completed_at IS NULL AND origin = 'provider_native'
        )
        SELECT driver, ownership, COUNT(*) FROM live GROUP BY driver, ownership
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }

        var count = Self()
        var appOwnedClaude = 0
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            if let driver = sqlite3_column_text(statement, 0), let engine = Engine(driver: String(cString: driver)) {
                let ownership = sqlite3_column_int(statement, 1)
                let total = Int(sqlite3_column_int(statement, 2))
                count.add(total, engine: engine, child: ownership != 0)
                if engine == .claude, ownership == 1 { appOwnedClaude = total }
            }
            result = sqlite3_step(statement)
        }
        return result == SQLITE_DONE ? (count, appOwnedClaude) : nil
    }
}
