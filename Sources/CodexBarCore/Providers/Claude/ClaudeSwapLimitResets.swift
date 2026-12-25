#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if os(macOS)
import Security
#endif

/// Supplements cswap's window cache with opt-in grant data. Never refreshes OAuth or redeems grants.
public enum ClaudeSwapLimitResets {
    struct Login: Sendable {
        let slot: String
        let email: String
        let identity: String
        let legacyIdentity: String
        let organization: String
        let isActive: Bool

        func matches(_ identity: String) -> Bool {
            identity == self.identity || identity == self.legacyIdentity
        }
    }

    struct Reading: Codable, Sendable {
        let identity: String
        let fetchedAt: Date
        let attemptedAt: Date
        let resets: ClaudeLimitResets?
        let failed: Bool
        var failures: Int? = nil
        var nextAttemptAt: Date? = nil
        var failureKind: String? = nil
        /// Truncated SHA-256 of the token used, so a re-login clears an old backoff.
        var tokenFingerprint: String? = nil
        var wasActive: Bool? = nil
        var noSeat: Bool? = nil
    }

    static func fingerprint(_ token: String?) -> String? {
        token.map { SHA256.hash(data: Data($0.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined() }
    }

    static func logins(home: URL) -> [Login] {
        let path = home.appendingPathComponent(".claude-swap-backup/sequence.json")
        guard let data = try? Data(contentsOf: path), data.count < 2 * 1024 * 1024,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accounts = root["accounts"] as? [String: [String: Any]], accounts.count <= 64 else { return [] }
        return accounts.keys.sorted().compactMap { slot in
            guard let number = Int(slot), number > 0, String(number) == slot,
                  let metadata = accounts[slot], let email = metadata["email"] as? String,
                  !email.contains("/"), !email.contains("\\"),
                  let legacy = try? JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys]),
                  let accountKey = ClaudeSwapUsage.statusLineAccountKey(
                      email: email, organization: metadata["organizationUuid"] as? String) else { return nil }
            let identity = ClaudeSwapUsage.signInKey(
                accountKey: accountKey, uuid: metadata["uuid"] as? String, added: metadata["added"] as? String)
            return Login(
                slot: slot,
                email: email,
                identity: identity,
                legacyIdentity: SHA256.hash(data: legacy).map { String(format: "%02x", $0) }.joined(),
                organization: metadata["organizationUuid"] as? String ?? "",
                isActive: root["activeAccountNumber"] as? Int == number)
        }
    }

    static func cacheURL(home: URL) -> URL {
        home.appendingPathComponent("Library/Caches/com.zain.agentmeter.menu/claude-limit-resets.json")
    }

    static func readings(home: URL) -> [String: Reading] {
        guard let data = try? Data(contentsOf: self.cacheURL(home: home)), data.count <= 2 * 1024 * 1024 else { return [:] }
        return (try? JSONDecoder().decode([String: Reading].self, from: data)) ?? [:]
    }

    public static func cached(home: URL, now: Date) -> [String: ClaudeLimitResets] {
        let readings = self.readings(home: home)
        return Dictionary(uniqueKeysWithValues: self.logins(home: home).compactMap { login in
            guard let reading = readings[login.slot], login.matches(reading.identity),
                  now.timeIntervalSince(reading.fetchedAt) >= 0,
                  now.timeIntervalSince(reading.fetchedAt) <= 7 * 86400, var resets = reading.resets else { return nil }
            resets.fetchedAt = reading.fetchedAt
            return ("claude:cswap:\(login.slot)", resets)
        })
    }

    private static let refreshGate = RefreshGate()
    private static let grantTransport: ProviderHTTPClient = {
        let configuration = ProviderHTTPClient.defaultConfiguration()
        configuration.urlCache = nil
        return ProviderHTTPClient(session: ProviderHTTPClient.redirectGuardedSession(configuration: configuration))
    }()

    public static func refresh(home: URL, now: Date = Date(), manual: Bool = false) async {
        guard let cache = try? UsagePoolClaudeCache.accounts(home: home, now: now) else { return }
        let accounts = UsagePoolClaudeCache.merging(feed: nil, cache: cache, now: now)
        await self.refresh(home: home, accounts: accounts, now: now, manual: manual)
    }

    package static func refresh(
        home: URL, accounts: [UsagePoolForecast.Account], now: Date = Date(), manual: Bool = false)
        async
    {
        await self.refresh(
            home: home,
            accounts: accounts,
            now: now,
            manual: manual,
            token: { self.accessToken($0, home: home, now: now) },
            transport: self.grantTransport)
    }

    static func refresh(
        home: URL, accounts: [UsagePoolForecast.Account], now: Date, manual: Bool = false,
        token: @escaping @Sendable (Login) -> String?, transport: any ProviderHTTPTransport,
        gap: Duration = .seconds(1)) async
    {
        guard await self.refreshGate.begin(home.path) else { return }
        await self.fetchReadings(
            home: home,
            accounts: accounts,
            now: now,
            manual: manual,
            token: token,
            transport: transport,
            gap: gap)
        await self.refreshGate.end(home.path)
    }

    private static func fetchReadings(
        home: URL, accounts: [UsagePoolForecast.Account], now: Date, manual: Bool,
        token: @escaping @Sendable (Login) -> String?, transport: any ProviderHTTPTransport, gap: Duration) async
    {
        let accounts = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        var readings = self.readings(home: home)
        let logins = self.logins(home: home)
        let clock = ContinuousClock()
        let started = clock.now
        var lastRequestEnded: ContinuousClock.Instant?
        let interval: TimeInterval = 6 * 3600
        for login in logins {
            guard !Task.isCancelled else { return }
            let previous = readings[login.slot]
            if !login.isActive { readings[login.slot]?.wasActive = false }
            guard let account = accounts["claude:cswap:\(login.slot)"],
                  account.claudeStatusLineAccountKey == ClaudeSwapUsage.statusLineAccountKey(
                      email: login.email, organization: login.organization),
                  account.claudeReadFailure != .disabled,
                  account.claudeReadFailure != .signInNeeded else { continue }
            let attempt = account.claudeLastAttempt
            guard Self.canProbe(attempt, now: now) else { continue }
            let seatless = account.claudeReadFailure == .noSeat || (previous?.noSeat == true
                && (account.measuredAt ?? .distantPast) <= (previous?.attemptedAt ?? .distantPast))
            guard seatless || account.measuredAt != nil || attempt?.outcome == .success else { continue }
            guard let accessToken = token(login) else { continue }
            let fingerprint = self.fingerprint(accessToken)
            let changedSignIn = previous.map {
                !login.matches($0.identity) || ($0.tokenFingerprint != nil && $0.tokenFingerprint != fingerprint)
            } ?? ((account.claudeAddedAt ?? .distantPast) > (attempt?.at ?? .distantFuture))
            let becameActive = login.isActive && previous?.wasActive != true
            let seatlessRetry = seatless && (manual || becameActive || changedSignIn)
            if !changedSignIn, let next = previous?.nextAttemptAt, next > now { continue }
            if !seatlessRetry {
                let lastCheck = previous?.attemptedAt ?? account.claudeNoSeatObservedAt ?? .distantPast
                guard now.timeIntervalSince(lastCheck) >= interval else { continue }
            }
            if let lastRequestEnded {
                do { try await clock.sleep(until: lastRequestEnded.advanced(by: gap)) }
                catch { return }
            }
            let elapsed = started.duration(to: clock.now).components
            let attemptedAt = now.addingTimeInterval(
                gap == .zero ? 0 : Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
            // A switch or another cswap process may have changed eligibility during the gap.
            let shared = UsagePoolClaudeCache.sharedAttempt(
                home: home, slot: login.slot, email: login.email, organization: login.organization)
            guard let current = self.logins(home: home).first(where: { $0.slot == login.slot }),
                  current.identity == login.identity, current.isActive == login.isActive,
                  Self.canProbe(shared, now: attemptedAt),
                  shared?.outcome != .noSeat || seatless else { continue }
            let prior = previous.flatMap { login.matches($0.identity) ? $0 : nil }
            var reading = Reading(
                identity: login.identity,
                fetchedAt: prior?.fetchedAt ?? attemptedAt,
                attemptedAt: attemptedAt,
                resets: prior?.resets,
                failed: true,
                failures: prior?.failures,
                tokenFingerprint: fingerprint,
                wasActive: login.isActive,
                noSeat: seatless)
            do {
                let response = try await ClaudeOAuthUsageFetcher.fetchUsage(
                    accessToken: accessToken, includeLimitResets: true, detectClaudeVersion: false,
                    now: attemptedAt, transport: transport)
                try Task.checkCancellation()
                reading.noSeat = false
                reading.failures = 0
                if let resets = response.limitResets {
                    reading = Reading(
                        identity: login.identity,
                        fetchedAt: attemptedAt,
                        attemptedAt: attemptedAt,
                        resets: resets,
                        failed: false,
                        failures: 0,
                        tokenFingerprint: fingerprint,
                        wasActive: login.isActive,
                        noSeat: false)
                } else {
                    reading.failureKind = "unavailable"
                }
            } catch {
                guard !Task.isCancelled else { return }
                reading.failureKind = "network"
                if let failure = error as? ClaudeGrantRequestError {
                    reading.failureKind = "http\(failure.status)"
                    if failure.noSeat { reading.noSeat = true }
                    if failure.status == 429 || failure.retryAfter != nil {
                        Self.applyBackoff(to: &reading, retryAfter: failure.retryAfter)
                    }
                } else if case let ClaudeOAuthFetchError.rateLimited(retryAfter) = error {
                    reading.failureKind = "http429"
                    Self.applyBackoff(to: &reading, retryAfter: retryAfter)
                }
            }
            lastRequestEnded = clock.now
            readings[login.slot] = reading
        }
        guard !Task.isCancelled else { return }
        // Do not persist a result under a slot that was replaced while its request was in flight.
        let current = self.logins(home: home)
        readings = readings
            .filter { slot, reading in current.contains { $0.slot == slot && $0.matches(reading.identity) } }
        let url = self.cacheURL(home: home)
        guard let data = try? JSONEncoder().encode(readings) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic])
    }

    private static func canProbe(_ attempt: ClaudeSwapUsage.Attempt?, now: Date) -> Bool {
        attempt?.outcome != .rateLimited && attempt?.outcome != .signInNeeded && attempt?.outcome != .disabled
            && (attempt?.retryAt ?? .distantPast) <= now
    }

    private static func applyBackoff(to reading: inout Reading, retryAfter: Date?) {
        let failures = min((reading.failures ?? 0) + 1, 4)
        reading.failures = failures
        let delay = min(2 * 3600 * pow(2, Double(failures - 1)), 12 * 3600)
        reading.nextAttemptAt = max(reading.attemptedAt.addingTimeInterval(delay), retryAfter ?? .distantPast)
    }

    static func accessToken(
        _ login: Login, home: URL, now: Date = Date(),
        keychain: (String, String) -> Data? = { ClaudeSwapLimitResets.keychain(service: $0, account: $1) }) -> String?
    {
        let root = home.appendingPathComponent(".claude-swap-backup")
        let slug = login.email.precomposedStringWithCanonicalMapping.map { character -> String in
            character.isASCII && (character.isLetter || character.isNumber || "._-".contains(character))
                ? String(character) : "_"
        }.joined()
        let profile = root.appendingPathComponent("sessions/\(login.slot)-\(slug)")
        let digest = SHA256.hash(data: Data(profile.path.precomposedStringWithCanonicalMapping.utf8))
            .map { String(format: "%02x", $0) }.joined().prefix(8)
        // Profile credentials rotate independently. Match cswap's preference for their latest generation.
        let config = (try? Data(contentsOf: profile.appendingPathComponent(".claude.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let identity = config?["oauthAccount"] as? [String: Any]
        let matches = identity?["emailAddress"] as? String == login.email
            && (login.organization.isEmpty || identity?["organizationUuid"] as? String == login.organization)
        let profileData = matches ? keychain("Claude Code-credentials-\(digest)", NSUserName())
            ?? (try? Data(contentsOf: profile.appendingPathComponent(".credentials.json"))) : nil
        let backupURL = root.appendingPathComponent("credentials/.creds-\(login.slot)-\(login.email).enc")
        let backup = profileData == nil ? (try? String(contentsOf: backupURL, encoding: .utf8))
            .flatMap { Data(base64Encoded: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            ?? keychain("claude-swap", "account-\(login.slot)-\(login.email)") : nil
        guard let data = profileData ?? backup,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = object["claudeAiOauth"] as? [String: Any] else { return nil }
        if let expiresAt = oauth["expiresAt"] as? Double,
           Date(timeIntervalSince1970: expiresAt / 1000) <= now { return nil }
        return oauth["accessToken"] as? String
    }

    // Claude Code rewrites these items on every token refresh, which drops AgentMeter from their
    // access list and re-prompts. /usr/bin/security created them, so reading through it never prompts.
    private static func keychain(service: String, account: String) -> Data? {
        #if os(macOS)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", service, "-a", account, "-w"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning, Date() < deadline { usleep(20000) }
        if process.isRunning {
            process.terminate()
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : Data(text.utf8)
        #else
        return nil
        #endif
    }
}

private actor RefreshGate {
    private var homes: Set<String> = []
    func begin(_ home: String) -> Bool { self.homes.insert(home).inserted }
    func end(_ home: String) { self.homes.remove(home) }
}
