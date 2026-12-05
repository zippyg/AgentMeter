import CodexBarCore
import Darwin
import Foundation
import SQLite3

struct LiveAgentCount: Equatable, Sendable {
    struct Breakdown: Equatable, Sendable {
        var sessions = 0
        var subagents = 0
        var open = 0

        var total: Int { self.sessions + self.subagents }

        var summary: String {
            "\(self.total.formatted()) · \(self.sessions.formatted()) top · \(self.subagents.formatted()) sub"
        }
    }

    var claude = Breakdown()
    var codex = Breakdown()
    var partial = false

    var total: Int {
        self.claude.total + self.codex.total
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
                    "Agent count Claude working=\(count.claude.total) open=\(count.claude.open) " +
                        "subagents=\(count.claude.subagents) Codex working=\(count.codex.total) open=\(count.codex.open) " +
                        "subagents=\(count.codex.subagents) observed=\(count.partial)")
            }
        }
    }

    private static let audit = Audit()

    private enum Engine {
        case claude
        case codex

        init?(driver: String) {
            switch driver {
            case "claudeAgent": self = .claude
            case "codex": self = .codex
            default: return nil
            }
        }
    }

    private mutating func add(_ count: Int, engine: Engine, child: Bool) {
        let breakdown = engine == .claude ? \Self.claude : \Self.codex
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
    }

    private static func executableEngine(_ path: String) -> Engine? {
        let components = path.split(separator: "/")
        switch components.last {
        case "codex", "codex-aarch64-apple-darwin", "codex-x86_64-apple-darwin":
            return .codex
        case "claude":
            return .claude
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
        let count = self.readHost()
        self.audit.record(count)
        return count
    }

    private static func readHost() -> Self? {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-U", NSUserName(), "-ww", "-o", "pid=,ppid=,args="]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let processes = String(bytes: data, encoding: .utf8) else { return nil }

        let home = FileManager.default.homeDirectoryForCurrentUser
        let t3Data = home.appendingPathComponent(".t3/userdata", isDirectory: true)
        struct Runtime: Decodable {
            let pid: Int
        }
        let runtime = try? JSONDecoder().decode(
            Runtime.self,
            from: Data(contentsOf: t3Data.appendingPathComponent("server-runtime.json")))
        return self.read(
            processes: processes,
            t3PID: runtime?.pid,
            database: t3Data.appendingPathComponent("statev2.sqlite"),
            cxOwners: self.readCxOwners(in: home.appendingPathComponent(".claude/codex-lanes")),
            claudeSessions: home.appendingPathComponent(".claude/sessions"),
            executablePath: self.executablePath)
    }

    static func read(
        processes: String,
        t3PID: Int?,
        database: URL,
        cxOwners: Set<Int> = [],
        claudeSessions: URL? = nil,
        executablePath: (Int) -> String?) -> Self
    {
        let hostProcesses = processes.split(whereSeparator: \.isNewline).compactMap { line -> HostProcess? in
            let fields = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            guard fields.count == 3, let pid = Int(fields[0]), let parent = Int(fields[1]) else { return nil }
            return HostProcess(pid: pid, parent: parent, command: String(fields[2]))
        }
        let byPID = Dictionary(hostProcesses.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let server = t3PID.flatMap { byPID[$0] }
        let verifiedServer = server.flatMap { process in
            process.command.contains("/T3 Code") || process.command.contains("/t3code")
                ? process.pid
                : nil
        }

        // A ready process can be idle or run many agents. T3 owns turn and child lifecycle.
        var count = verifiedServer == nil ? Self() : self.readT3(database: database) ?? Self(partial: true)
        var standalone: [Int: Engine] = [:]
        for process in hostProcesses {
            let words = process.words
            // A script can look like an agent in ps while its executable is Python or a shell.
            guard let argv0 = words.first.map(String.init), let engine = self.executableEngine(argv0),
                  !self.isTemporaryExecutable(argv0), let path = executablePath(process.pid),
                  self.executableEngine(path) == engine, !self.isTemporaryExecutable(path)
            else { continue }
            let args = words.dropFirst()
            if args.contains("--chrome-native-host") { continue }
            var ancestor = byPID[process.parent]
            var isT3 = false
            while let current = ancestor {
                if current.pid == verifiedServer {
                    isT3 = true
                    break
                }
                guard current.parent > 1, current.parent != current.pid else { break }
                ancestor = byPID[current.parent]
            }
            if isT3 { continue }

            if engine == .codex, args.first == "app-server" {
                count.partial = true
                continue
            }
            // Standalone engines can host subagents in process. Mark that work as partial.
            let first = args.first ?? ""
            let administrative: [Substring] = ["auth", "agents", "doctor", "mcp", "plugin", "setup-token", "update"]
            let codexSessions: [Substring] = ["exec", "e", "resume", "fork", "review"]
            let session = !args.contains("--version") && !args.contains("--help") &&
                (first.isEmpty || first.hasPrefix("-") ||
                    (engine == .claude && !administrative.contains(first)) ||
                    (engine == .codex && codexSessions.contains(first)))
            if session {
                standalone[process.pid] = engine
                count.partial = true
            }
        }
        for (pid, engine) in standalone {
            var ancestor = byPID[pid]?.parent
            var child = false
            while let current = ancestor, current > 1 {
                let ownedCx = engine == .codex && cxOwners.contains(current) &&
                    byPID[current]?.words.prefix(2).contains(where: { $0.split(separator: "/").last == "cx" }) == true
                if ownedCx { break }
                if standalone[current] != nil {
                    child = true
                    break
                }
                guard let parent = byPID[current]?.parent, parent != current else { break }
                ancestor = parent
            }
            if !child {
                let breakdown = engine == .claude ? \Self.claude : \Self.codex
                count[keyPath: breakdown].open += 1
            }
            let status = engine == .claude ? claudeSessions.flatMap { self.claudeStatus(pid: pid, in: $0) } : nil
            if status == nil || status == "busy" {
                count.add(1, engine: engine, child: child)
            }
        }
        return count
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

    private static func readCxOwners(in directory: URL) -> Set<Int> {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: .skipsHiddenFiles)
        else { return [] }

        // A registry entry can outlive its lane. The caller also requires a live cx ancestor.
        return Set(files.compactMap { file in
            guard file.pathExtension == "lane",
                  let data = try? String(contentsOf: file, encoding: .utf8) else { return nil }
            let fields = data.split(separator: "|", maxSplits: 11, omittingEmptySubsequences: false)
            guard fields.count >= 12, fields[0] == "2" || fields[0] == "3", fields[4] == "run",
                  !fields[10].isEmpty, fields[10] != "-" else { return nil }
            return Int(fields[1])
        })
    }

    private static func readT3(database: URL) -> Self? {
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
            ) AS child
            FROM orchestration_v2_projection_runs r
            JOIN orchestration_v2_projection_provider_threads p ON p.provider_thread_id = r.provider_thread_id
            WHERE r.status = 'running' AND r.completed_at IS NULL
            UNION ALL
            SELECT driver, 1 FROM orchestration_v2_projection_subagents
            WHERE status = 'running' AND completed_at IS NULL AND origin = 'provider_native'
        )
        SELECT driver, child, COUNT(*) FROM live GROUP BY driver, child
        """
        let openSQL = """
        SELECT p.driver, 0, COUNT(*)
        FROM orchestration_v2_projection_threads t
        JOIN orchestration_v2_projection_provider_threads p ON p.provider_thread_id = t.active_provider_thread_id
        WHERE t.archived_at IS NULL AND t.deleted_at IS NULL
          AND json_extract(t.payload_json, '$.settledAt') IS NULL
          AND NOT EXISTS (
              SELECT 1 FROM orchestration_v2_projection_subagents s
              WHERE s.origin = 'app_owned' AND s.child_thread_id = t.thread_id
          )
        GROUP BY p.driver
        """
        func rows(_ query: String, consume: (Engine, Int32, Int) -> Void) -> Bool {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(statement) }

            var result = sqlite3_step(statement)
            while result == SQLITE_ROW {
                if let driver = sqlite3_column_text(statement, 0), let engine = Engine(driver: String(cString: driver)) {
                    consume(engine, sqlite3_column_int(statement, 1), Int(sqlite3_column_int(statement, 2)))
                }
                result = sqlite3_step(statement)
            }
            return result == SQLITE_DONE
        }

        var count = Self()
        guard rows(sql, consume: { count.add($2, engine: $0, child: $1 != 0) }) else { return nil }
        let hasOpenCount = rows(openSQL) { engine, _, number in
            let breakdown = engine == .claude ? \Self.claude : \Self.codex
            count[keyPath: breakdown].open = number
        }
        count.partial = !hasOpenCount
        count.claude.open = max(count.claude.open, count.claude.sessions)
        count.codex.open = max(count.codex.open, count.codex.sessions)
        return count
    }
}
