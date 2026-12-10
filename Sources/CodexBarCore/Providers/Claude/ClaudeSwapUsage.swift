import CoreFoundation
import Crypto
import Foundation

/// Sanitized account data only. The feed's email, alias and raw errors never enter exported state.
public enum ClaudeSwapUsage {
    public enum FeedError: Error { case invalidFeed }

    private static let log = CodexBarLog.logger(LogCategories.claudeUsage)

    package enum ReadFailure: Equatable, Sendable {
        case rateLimited, noSeat, signInNeeded, disabled

        static func isNoSeat(_ error: String?) -> Bool {
            error == "http-403" || error?.localizedCaseInsensitiveContains(
                "organization has disabled Claude subscription access") == true
        }

        init?(status: String?, error: String?, disabled: Bool = false) {
            if disabled {
                self = .disabled
                return
            }
            if Self.isNoSeat(error) {
                self = .noSeat
                return
            }
            switch (status, error) {
            case (_, "http-429"): self = .rateLimited
            case ("api_key", _): self = .noSeat
            case ("relogin_required", _), ("token_expired", _), ("no_credentials", _),
                 ("foreign_credential", _), (_, "http-401"), (_, "invalid_grant"):
                self = .signInNeeded
            default: return nil
            }
        }
    }

    package enum Outcome: String, Sendable {
        case success, rateLimited, noSeat, signInNeeded, disabled, failed

        init(_ failure: ReadFailure?) {
            self = switch failure {
            case .rateLimited: .rateLimited
            case .noSeat: .noSeat
            case .signInNeeded: .signInNeeded
            case .disabled: .disabled
            case nil: .failed
            }
        }
    }

    package struct Attempt: Equatable, Sendable {
        let at: Date?
        let outcome: Outcome
        var retryAt: Date?
    }

    package struct Reading: Equatable, Sendable {
        package let measuredAt: Date?
        let failure: ReadFailure?
        let originalWindows: [AgentMeterUsageWindow]?
        let accountKey: String?
        let attempt: Attempt?
    }

    static func statusLineAccountKey(email: String?, organization: String?) -> String? {
        guard let email, !email.isEmpty else { return nil }
        let canonicalEmail = email.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        return SHA256.hash(data: Data("\(canonicalEmail)\0\(organization ?? "")".utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    static func signInKey(accountKey: String, uuid: String?, added: String?) -> String {
        let parts = [accountKey, uuid ?? "", added ?? ""]
        return SHA256.hash(data: Data(parts.joined(separator: "\0").utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    public static func executable(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String?
    {
        self.pathDirectories(environment: environment, home: home)
            .map { URL(fileURLWithPath: $0).appendingPathComponent("cswap").path }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static func pathDirectories(environment: [String: String], home: URL) -> [String] {
        let paths = (environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":").map(String.init) + [
            home.appendingPathComponent(".local/bin").path,
            home.appendingPathComponent(".bun/bin").path,
            "/opt/homebrew/bin", "/usr/local/bin",
        ]
        return paths.filter { $0.hasPrefix("/") }
    }

    public static func fetch(forceLive: Bool = false) async throws -> [AgentMeterProviderSnapshot]? {
        try await self.fetch(
            forceLive: forceLive,
            environment: ProcessInfo.processInfo.environment,
            home: FileManager.default.homeDirectoryForCurrentUser,
            loginPATH: forceLive ? LoginShellPathCache.shared.current : nil)
    }

    static func fetch(
        forceLive: Bool, environment: [String: String], home: URL, loginPATH: [String]? = nil
    ) async throws -> [AgentMeterProviderSnapshot]? {
        let binary = self.executable(environment: environment, home: home)
        var environment = environment
        if forceLive {
            environment["PATH"] = PathBuilder.effectivePATH(purposes: [.rpc], env: environment, loginPATH: loginPATH)
        }
        let refreshBinary = forceLive ? self.pinExecutable(nextTo: binary, home: home, environment: environment) : nil
        return try await self.fetch(
            binary: binary, timeout: 10, refreshBinary: refreshBinary, forceLive: forceLive,
            environment: environment, home: home)
    }

    static func pinExecutable(
        nextTo binary: String?,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment) -> String?
    {
        let directories = [binary.map { URL(fileURLWithPath: $0).deletingLastPathComponent().path },
                           home.appendingPathComponent(".local/bin").path].compactMap { $0 }
        return (directories + self.pathDirectories(environment: environment, home: home))
            .map { URL(fileURLWithPath: $0).appendingPathComponent("cswap-pin").path }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func fetch(
        binary: String?, timeout: TimeInterval, refreshBinary: String? = nil, refreshTimeout: TimeInterval = 45,
        forceLive: Bool = false,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) async throws -> [AgentMeterProviderSnapshot]? {
        guard let binary else { return nil }
        var environment = self.childEnvironment(environment)
        let live = forceLive || refreshBinary != nil
        let startedAt = Date()
        var refreshSucceeded = false
        if live {
            // cswap-pin uses /usr/bin/env python3. Finder's PATH can omit the installed interpreter.
            environment["PATH"] = self.pathDirectories(environment: environment, home: home).joined(separator: ":")
        }
        if let refreshBinary {
            do {
                _ = try await SubprocessRunner.run(
                    binary: refreshBinary,
                    arguments: ["refresh"],
                    environment: environment,
                    timeout: refreshTimeout,
                    standardInput: FileHandle.nullDevice,
                    label: "cswap-pin-refresh")
                refreshSucceeded = true
            } catch {
                try Task.checkCancellation()
                self.log.warning("cswap-pin refresh failed, reading cached Claude usage")
            }
            try Task.checkCancellation()
        } else if live {
            self.log.warning("cswap-pin not found, reading cached Claude usage")
        }
        let result = try await SubprocessRunner.run(
            binary: binary,
            arguments: ["list", "--json"],
            environment: environment,
            timeout: timeout,
            standardInput: FileHandle.nullDevice,
            label: "cswap-list")
        let data = Data(result.stdout.utf8)
        guard live else { return try self.parse(data) }
        let cache = (try? UsagePoolClaudeCache.accounts(home: home, now: Date())) ?? []
        return try self.parse(data, refreshStartedAt: startedAt, refreshSucceeded: refreshSucceeded, cache: cache)
    }

    /// Only what a uv-installed CLI needs to find its home, cache and locale. The app's own
    /// environment can carry tokens; claude-swap reads its credentials itself.
    static func childEnvironment(
        _ environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: String]
    {
        let keep: Set = [
            "PATH",
            "HOME",
            "USER",
            "LOGNAME",
            "SHELL",
            "TMPDIR",
            "LANG",
            "LC_ALL",
            "LC_CTYPE",
            "XDG_CACHE_HOME",
            "XDG_CONFIG_HOME",
            "XDG_DATA_HOME",
            "UV_CACHE_DIR",
        ]
        return environment.filter { keep.contains($0.key) }
    }

    public static func parse(_ data: Data, now: Date = Date()) throws -> [AgentMeterProviderSnapshot] {
        try self.parse(data, now: now, refreshStartedAt: nil, refreshSucceeded: false, cache: [])
    }

    private static func parse(
        _ data: Data, now: Date = Date(), refreshStartedAt: Date?, refreshSucceeded: Bool,
        cache: [UsagePoolForecast.Account]
    ) throws -> [AgentMeterProviderSnapshot] {
        guard data.count <= 2 * 1024 * 1024 else { throw FeedError.invalidFeed }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              self.number(root["schemaVersion"]) == 1,
              root["error"] == nil || root["error"] is NSNull,
              let accounts = root["accounts"] as? [[String: Any]], accounts.count <= 64
        else { throw FeedError.invalidFeed }
        var seen = Set<Int>()
        let activeNumber = self.number(root["activeAccountNumber"])
        let flagged = accounts.filter { self.boolean($0["active"]) == true }
            .compactMap { self.number($0["number"]) }
        let active: Int? = if let activeNumber {
            flagged.isEmpty || flagged == [activeNumber] ? activeNumber : nil
        } else {
            flagged.count == 1 ? flagged.first : nil
        }
        return try accounts.map { account in
            guard let number = self.number(account["number"]), number > 0, seen.insert(number).inserted else {
                throw FeedError.invalidFeed
            }
            let disabled = self.boolean(account["disabled"]) == true
            let hasError = account["usageError"].map { !($0 is NSNull) } ?? false
            let live = account["usageStatus"] as? String == "ok" && !hasError
            let usage = (live ? account["usage"] : account["lastGoodUsage"]) as? [String: Any] ?? [:]
            let fetchedAt = self.date(account[live ? "usageFetchedAt" : "lastGoodFetchedAt"])
            let age = self.nonnegative(account[live ? "usageAgeSeconds" : "lastGoodAgeSeconds"])
                .map { min($0, 100 * 365 * 86400) }
            let measuredAt = [fetchedAt, age.map { now.addingTimeInterval(-$0) }]
                .compactMap(\.self).min().map { min($0, now) }
            let updatedAt = measuredAt ?? (live ? now : now.addingTimeInterval(-15 * 60))
            let windows = self.windows(usage, now: now)
            let snapshotWindows = windows.map { window in
                guard let reset = window.resetsAt, reset <= now else { return window }
                return AgentMeterUsageWindow(
                    id: window.id,
                    title: window.title,
                    usedPercent: 0,
                    remainingPercent: 100,
                    resetsAt: nil,
                    resetDescription: "Reset since last reading",
                    windowMinutes: window.windowMinutes)
            }
            let spend: AgentMeterSpendSummary? = (usage["spend"] as? [String: Any]).flatMap { raw in
                guard let used = self.nonnegative(raw["used"]), let limit = self.nonnegative(raw["limit"]),
                      limit > 0 else { return nil }
                let currency = raw["currency"] as? String ?? "USD"
                guard currency.range(of: "^[A-Za-z]{3}$", options: .regularExpression) != nil else { return nil }
                return AgentMeterSpendSummary(
                    used: used,
                    limit: limit,
                    remaining: max(0, limit - used),
                    currencyCode: currency,
                    resetsAt: self.date(raw["resetsAt"]))
            }
            let staleAfter = updatedAt.addingTimeInterval(15 * 60)
            let status: AgentMeterProviderStatus = disabled ? .unavailable : windows
                .isEmpty && spend == nil ? .unavailable :
                (!live || staleAfter <= now) ? .stale : .ok
            var snapshot = AgentMeterProviderSnapshot(
                id: "claude:cswap:\(number)",
                displayName: "Claude",
                providerID: "claude",
                accountID: "cswap:\(number)",
                isActiveCLI: disabled ? false : active.map { $0 == number },
                accountLabel: ["Account \(number)", self.boolean(account["isOrganization"]).map {
                    $0 ? "Organization" : "Personal"
                }].compactMap(\.self).joined(separator: " · "),
                accountDisplayHint: self.displayHint(account),
                windows: snapshotWindows,
                spend: spend,
                source: AgentMeterSourceDescriptor(confidence: .local, label: "claude-swap"),
                status: status,
                updatedAt: updatedAt,
                staleAfter: staleAfter,
                lastError: disabled ? "Account disabled in claude-swap." :
                    live ? nil : self.staleReason(account, measuredAt: measuredAt, now: now))
            let readDate = windows.isEmpty ? nil : measuredAt
            let failure = ReadFailure(
                status: account["usageStatus"] as? String,
                error: account["usageError"] as? String,
                disabled: disabled)
            let originalWindows = windows == snapshotWindows ? nil : windows
            let accountKey = self.statusLineAccountKey(
                email: account["email"] as? String, organization: account["organizationUuid"] as? String)
            let attempt: Attempt? = if disabled {
                Attempt(at: nil, outcome: .disabled)
            } else if live {
                measuredAt.map { Attempt(at: $0, outcome: .success) }
            } else if hasError || failure != nil {
                Attempt(
                    at: self.date(account["usageAttemptedAt"]),
                    outcome: account["usageStatus"] as? String == "api_key" ? .signInNeeded : Outcome(failure),
                    retryAt: self.date(account["usageRetryAt"]))
            } else { nil }
            if readDate != nil || attempt != nil || originalWindows != nil || accountKey != nil {
                snapshot.claudeSwapReading = Reading(
                    measuredAt: readDate, failure: failure, originalWindows: originalWindows, accountKey: accountKey,
                    attempt: attempt)
            }
            if let refreshStartedAt {
                let cached = accountKey.flatMap { key in
                    cache.first { $0.id == snapshot.id && $0.claudeStatusLineAccountKey == key }
                }
                // The feed rounds absolute timestamps down to seconds and age to tenths.
                // Its raw cache also exposes refusals hidden behind a last-good value.
                let read = cached?.measuredAt ?? age.map { now.addingTimeInterval(-$0 + 0.05) } ?? fetchedAt
                let confirmed = read.map { $0 >= refreshStartedAt } == true
                let refused = cached?.claudeLastAttempt.map { $0.outcome != .success } ?? false
                snapshot.claudeLiveRefreshSucceeded = refreshSucceeded && confirmed && !refused && status == .ok
            }
            return snapshot
        }
    }

    private static func windows(_ usage: [String: Any], now: Date) -> [AgentMeterUsageWindow] {
        var windows = ["fiveHour", "sevenDay"].compactMap { key -> AgentMeterUsageWindow? in
            guard let raw = usage[key] as? [String: Any],
                  let percent = self.nonnegative(raw["pct"]) else { return nil }
            let session = key == "fiveHour"
            let reset = self.date(raw["resetsAt"])
            let pace = !session && (reset ?? .distantFuture) > now ? self.pace(raw) : nil
            return AgentMeterUsageWindow(
                id: session ? "session" : "weekly",
                title: session ? "5-hour" : "Weekly",
                rateWindow: RateWindow(
                    usedPercent: percent, windowMinutes: session ? 300 : 10080, resetsAt: reset, resetDescription: nil),
                feedPace: pace)
        }
        var windowIDs = Set(windows.map(\.id))
        for scope in (usage["scoped"] as? [[String: Any]] ?? []).prefix(64) {
            guard let name = scope["name"] as? String, name.count <= 80,
                  name.range(
                      of: "^(?:Claude )?(?:Sonnet|Opus|Haiku|Fable)(?: [0-9]+(?:[.][0-9]+)*)?(?: only)?$",
                      options: [.regularExpression, .caseInsensitive]) != nil,
                  !AgentMeterSnapshotSecurity.containsSensitiveMaterial(Data(name.utf8)),
                  let percent = self.nonnegative(scope["pct"]) else { continue }
            let id = "model:" + name.lowercased()
            guard windowIDs.insert(id).inserted else { continue }
            let reset = self.date(scope["resetsAt"])
            windows.append(AgentMeterUsageWindow(
                id: id,
                title: name,
                rateWindow: RateWindow(
                    usedPercent: percent, windowMinutes: nil, resetsAt: reset, resetDescription: nil),
                feedPace: (reset ?? .distantFuture) > now ? self.pace(scope) : nil))
        }
        return windows
    }

    private static let accountKeysCache = StatCachedFile<[Int: [String]]>()

    /// Usage-attribution keys per claude-swap slot: "slot:N" plus the fingerprint of the slot's
    /// account id, read from claude-swap's own account list. Only each account's `uuid` is read.
    public static func accountKeys(
        home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [Int: [String]]
    {
        let url = home.appendingPathComponent(".claude-swap-backup/sequence.json")
        return self.accountKeysCache.load(url: url) { data in
            guard data.count <= 1024 * 1024,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let accounts = root["accounts"] as? [String: Any] else { return [:] }
            var keys: [Int: [String]] = [:]
            for (raw, value) in accounts {
                guard let number = Int(raw), number > 0 else { continue }
                var entry = ["slot:\(number)"]
                if let uuid = (value as? [String: Any])?["uuid"] as? String, !uuid.isEmpty {
                    entry.append(CostUsageScanner.claudeAccountKey(uuid: uuid))
                }
                keys[number] = entry
            }
            return keys
        } ?? [:]
    }

    /// Why a card shows an old reading, in words: its age and the fetch failure, never raw error text.
    static func staleReason(_ account: [String: Any], measuredAt: Date?, now: Date) -> String {
        let measured = measuredAt ?? self.nonnegative(account["lastGoodAgeSeconds"]).map { now.addingTimeInterval(-$0) }
        let age = measured.map { "Last reading \(self.ageText(now.timeIntervalSince($0))) ago" } ?? "No recent reading"
        let cause: String? = switch account["usageError"] as? String {
        case "http-429": "Anthropic is rate-limiting the usage check"
        case "http-401": "sign-in needs refreshing"
        case "http-403": "No seat (403)"
        case let error where ReadFailure.isNoSeat(error): "No seat"
        case .some: "usage check failed"
        case .none: nil
        }
        let retry = self.date(account["usageRetryAt"]).flatMap { at -> String? in
            guard at > now else { return nil }
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm"
            return "retry \(formatter.string(from: at))"
        }
        return ([age, cause, retry].compactMap(\.self)).joined(separator: "; ") + "."
    }

    static func ageText(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int(seconds / 60))
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60
        return hours < 48 ? "\(hours)h" : "\(hours / 24)d"
    }

    /// Name for a seat, for menu display only.
    ///
    /// `isOrganization` cannot tell the seats apart: a personal Max seat reports true just as a
    /// Team seat does. `organizationName` does differ, but a personal seat's is auto-generated
    /// from the account email, so showing it raw puts an email address in the menu bar. Those are
    /// reported as "Personal" instead, leaving real organisation names to identify work seats.
    static func seatName(_ account: [String: Any]) -> String? {
        guard let raw = account["organizationName"] as? String else { return nil }
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        return name.contains("@") ? "Personal" : name
    }

    /// Prefer the user's alias when naming a seat in the menu.
    static func displayHint(_ account: [String: Any]) -> String? {
        self.alias(account) ?? self.seatName(account)
    }

    /// A user-set alias such as "work-2". Long values and anything with "@" are dropped, so an
    /// email used as an alias never reaches the menu. Like the seat name, it is display state only.
    static func alias(_ account: [String: Any]) -> String? {
        guard let raw = account["alias"] as? String else { return nil }
        let alias = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !alias.isEmpty, alias.count <= 32, !alias.contains("@"),
              !AgentMeterSnapshotSecurity.containsSensitiveMaterial(Data(alias.utf8)) else { return nil }
        return alias
    }

    private static func boolean(_ value: Any?) -> Bool? {
        guard let value = value as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value.boolValue
    }

    private static func pace(_ raw: [String: Any]) -> AgentMeterFeedPace? {
        let expected = self.nonnegative(raw["expectedPct"]).flatMap { $0 <= 100 ? $0 : nil }
        let ahead = self.boolean(raw["aheadOfPace"])
        let exhaustion = self.date(raw["projectedExhaustionAt"])
        let lasts = self.boolean(raw["willLastToReset"])
        guard expected != nil || ahead != nil || exhaustion != nil || lasts != nil else { return nil }
        return AgentMeterFeedPace(
            expectedPct: expected,
            aheadOfPace: ahead,
            projectedExhaustionAt: exhaustion,
            willLastToReset: lasts)
    }

    private static func nonnegative(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue >= 0 else { return nil }
        return number.doubleValue
    }

    private static func number(_ value: Any?) -> Int? {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue > 0, value.doubleValue < Double(Int.max),
              value.doubleValue.rounded() == value.doubleValue else { return nil }
        return value.intValue
    }

    private static func date(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}

extension AgentMeterProviderSnapshot {
    public var usageProviderID: String {
        self.providerID ?? self.id
    }

    public var accountDisplayName: String {
        [
            self.displayName,
            self.accountDisplayHint ?? self.accountLabel,
            self.isActiveCLI == true ? "CLI active" : nil,
        ]
            .compactMap(\.self).joined(separator: " · ")
    }

    public var claudeSwapUsageSnapshot: UsageSnapshot {
        self.claudeSwapUsageSnapshot(windows: self.windows)
    }

    package var claudeSwapLastGoodSnapshot: UsageSnapshot {
        self.claudeSwapUsageSnapshot(windows: self.claudeSwapReading?.originalWindows ?? self.windows)
    }

    private func claudeSwapUsageSnapshot(windows: [AgentMeterUsageWindow]) -> UsageSnapshot {
        func rate(_ window: AgentMeterUsageWindow?) -> RateWindow? {
            guard let window, let used = window.usedPercent else { return nil }
            return RateWindow(
                usedPercent: used,
                windowMinutes: window.windowMinutes,
                resetsAt: window.resetsAt,
                resetDescription: window.resetDescription)
        }
        return UsageSnapshot(
            primary: rate(windows.first { $0.id == "session" }),
            secondary: rate(windows.first { $0.id == "weekly" }),
            extraRateWindows: windows.filter { $0.id != "session" && $0.id != "weekly" }.compactMap { window in
                rate(window).map { NamedRateWindow(id: window.id, title: window.title, window: $0) }
            },
            providerCost: self.spend.flatMap { spend in
                guard let used = spend.used, let limit = spend.limit else { return nil }
                return ProviderCostSnapshot(
                    used: used,
                    limit: limit,
                    currencyCode: spend.currencyCode,
                    period: spend.period,
                    resetsAt: spend.resetsAt,
                    updatedAt: self.updatedAt)
            },
            updatedAt: self.updatedAt)
    }
}
