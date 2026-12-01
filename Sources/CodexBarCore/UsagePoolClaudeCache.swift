import Foundation

/// Decodes only supplied cache bytes. Does not read disk, poll, switch accounts or retain emails.
public enum UsagePoolClaudeCache {
    package static let liveReadingAge: TimeInterval = 600

    public enum CacheError: Error { case invalidCache }

    public static func accounts(
        usage: Data, sequence: Data, umbrella: Data, umbrellaState: Data? = nil, now: Date,
        calibratedCapacities: [String: Double] = [:]) throws -> [UsagePoolForecast.Account]
    {
        guard [usage, sequence, umbrella].allSatisfy({ $0.count <= 2 * 1024 * 1024 }),
              let cache = try? JSONDecoder().decode(Cache.self, from: usage), [1, 2].contains(cache.schemaVersion),
              let sequence = try? JSONDecoder().decode(Sequence.self, from: sequence),
              let umbrella = try? JSONDecoder().decode(Umbrella.self, from: umbrella),
              sequence.accounts.count <= 64, cache.accounts.count <= 64 else { throw CacheError.invalidCache }
        let state: UmbrellaState?
        if let umbrellaState {
            guard umbrellaState.count <= 2 * 1024 * 1024,
                  let decoded = try? JSONDecoder().decode(UmbrellaState.self, from: umbrellaState) else {
                throw CacheError.invalidCache
            }
            state = decoded
        } else { state = nil }
        let keys = Set(sequence.accounts.keys).union(cache.accounts.keys)
        let slots = keys.compactMap(Int.init).sorted()
        guard slots.count == keys.count, slots.allSatisfy({ $0 > 0 }),
              keys.allSatisfy({ String(Int($0) ?? 0) == $0 }) else {
            throw CacheError.invalidCache
        }
        let activeEmail = sequence.activeAccountNumber.flatMap { sequence.accounts[String($0)]?.email }
        let overflowed = umbrella.enabled != false && activeEmail != nil && activeEmail == umbrella.personal
        let chosenWork = state?.chosen_work.flatMap { identity -> Int? in
            guard identity.count == 2 else { return nil }
            let matches = slots.filter {
                let metadata = sequence.accounts[String($0)]
                return metadata?.email == identity[0] &&
                    (metadata?.organizationUuid.map { $0 == identity[1] } ?? true)
            }
            return matches.count == 1 ? matches.first : nil
        }
        var workNumber = 0
        return slots.map { slot in
            let metadata = sequence.accounts[String(slot)]
            let reading = cache.accounts[String(slot)]
            let personal = umbrella.enabled != false && metadata?.email != nil && metadata?.email == umbrella.personal
            if !personal { workNumber += 1 }
            let fallback = personal ? "Personal" : "Work-\(workNumber)"
            let alias = metadata?.alias?.trimmingCharacters(in: .whitespacesAndNewlines)
            // A misconfigured alias must not expose an email address as a display name.
            let label = alias.flatMap { !$0.isEmpty && !$0.contains("@") ? $0 : nil } ?? fallback
            let id = "claude:cswap:\(slot)"
            let hasError = !(reading?.lastError ?? "").isEmpty
            // Schema 2 advances the row's fetchedAt only on success, including after a later refusal.
            let measuredAt = (reading?.lastGood?.fetchedAt ??
                (cache.schemaVersion == 2 || !hasError ? reading?.fetchedAt : nil))
                .flatMap { $0.isFinite ? Date(timeIntervalSince1970: $0) : nil }
            let unavailable = measuredAt == nil || reading?.lastGood?.seven_day == nil ||
                hasError
            let scoped = (reading?.lastGood?.scoped ?? []).enumerated().compactMap { index, window -> NamedRateWindow? in
                guard let name = window.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty, let rate = window.rate(minutes: 10080) else { return nil }
                return NamedRateWindow(id: "scoped-\(index)", title: name, window: rate)
            }
            var account = UsagePoolForecast.Account(
                id: id, displayName: label,
                weekly: reading?.lastGood?.seven_day?.rate(minutes: 10080),
                session: reading?.lastGood?.five_hour?.rate(minutes: 300), scoped: scoped,
                measuredAt: measuredAt,
                refusedSince: unavailable ? reading?.lastAttemptAt.flatMap {
                    $0.isFinite ? Date(timeIntervalSince1970: $0) : nil
                } ?? now.addingTimeInterval(-7 * 86400) : nil,
                isActive: !personal && (overflowed
                    ? slot == chosenWork
                    : slot == sequence.activeAccountNumber),
                isPersonal: personal,
                calibratedCapacity: calibratedCapacities[id],
                isRateLimited: reading?.lastError == "http-429",
                // sequence.json's activeAccountNumber is the login claude-swap has signed in now.
                isCurrentLogin: sequence.activeAccountNumber.map { $0 == slot })
            account.claudeReadFailure = ClaudeSwapUsage.ReadFailure(status: nil, error: reading?.lastError)
            account.claudeStatusLineAccountKey = ClaudeSwapUsage.statusLineAccountKey(
                email: metadata?.email, organization: metadata?.organizationUuid)
            account.claudeAddedAt = metadata?.added.flatMap {
                try? Date($0, strategy: .iso8601)
            }
            return account
        }
    }

    /// Feed snapshots carry the reported windows. The state files carry the switcher's chosen work
    /// login, and can contain a newer reading or failure before the next scheduled feed refresh.
    package static func merging(
        feed: [AgentMeterProviderSnapshot]?,
        cache: [UsagePoolForecast.Account],
        now: Date,
        statusLineUsage: (String) -> Data? = { _ in nil }) -> [UsagePoolForecast.Account]
    {
        guard let feed, feed.contains(where: { $0.accountID != nil }) else {
            return cache.map { self.withStatusLine($0, now: now, read: statusLineUsage) }
        }
        let cachedAccounts = Dictionary(uniqueKeysWithValues: cache.map { ($0.id, $0) })
        return feed.compactMap { snapshot in
            guard let id = snapshot.accountID else { return nil }
            let cached = cachedAccounts[snapshot.id]
            let feedKey = snapshot.claudeSwapReading?.accountKey
            if let cached, let rosterKey = cached.claudeStatusLineAccountKey, let feedKey, rosterKey != feedKey {
                return self.withStatusLine(cached, now: now, read: statusLineUsage)
            }
            let measuredAt = snapshot.claudeSwapReading?.measuredAt
            let difference = measuredAt.flatMap { date in cached?.measuredAt?.timeIntervalSince(date) }
            // The JSON feed rounds its timestamp to seconds.
            let cacheIsNewer = difference.map { $0 > 1 } == true
            let sameReading = difference.map { abs($0) <= 1 } == true
            let useCache = cacheIsNewer || snapshot.windows.isEmpty
            let feedFailure = snapshot.claudeSwapReading?.failure
            let failure = cacheIsNewer && feedFailure != .disabled ? cached?.claudeReadFailure
                : feedFailure ?? (sameReading || useCache ? cached?.claudeReadFailure : nil)
            let usage = snapshot.claudeSwapLastGoodSnapshot
            let name = cached?.displayName ?? snapshot.accountDisplayHint ?? "Account " + id.dropFirst("cswap:".count)
            let feedUnavailable = snapshot.lastError != nil || snapshot.status == .unavailable
                || snapshot.status == .error
            let unavailable = failure != nil || (cacheIsNewer ? cached?.refusedSince != nil : feedUnavailable)
            var account = UsagePoolForecast.Account(
                id: snapshot.id,
                displayName: name,
                weekly: useCache ? cached?.weekly : usage.secondary,
                session: useCache ? cached?.session : usage.primary,
                scoped: useCache ? cached?.scoped ?? [] : usage.extraRateWindows ?? [],
                measuredAt: useCache ? cached?.measuredAt : measuredAt,
                refusedSince: unavailable ? cached?.refusedSince ?? now : nil,
                isActive: cached?.isActive ?? false,
                isPersonal: cached?.isPersonal ?? false,
                calibratedCapacity: cached.flatMap { $0.sizeEstimated ? nil : $0.capacity },
                isRateLimited: failure == .rateLimited,
                isCurrentLogin: cached?.isCurrentLogin ?? snapshot.isActiveCLI)
            account.claudeReadFailure = failure
            account.claudeLimitResets = cached?.claudeLimitResets
            account.claudeAddedAt = cached?.claudeAddedAt
            account.claudeStatusLineAccountKey = cached?.claudeStatusLineAccountKey ?? feedKey
            let latest = [cached?.measuredAt, measuredAt].compactMap { $0 }.max()
            return self.withStatusLine(account, now: now, newerThan: latest, read: statusLineUsage)
        }
    }

    private static func withStatusLine(
        _ account: UsagePoolForecast.Account, now: Date, newerThan: Date? = nil, read: (String) -> Data?)
        -> UsagePoolForecast.Account
    {
        switch account.claudeReadFailure {
        case .noSeat, .signInNeeded, .disabled: return account
        case .rateLimited, nil: break
        }
        guard let key = account.claudeStatusLineAccountKey, let data = read(key), data.count <= 4096,
              let record = try? JSONDecoder().decode(StatusLineRecord.self, from: data),
              record.account_key == key, record.measured_at.isFinite else { return account }
        let measured = Date(timeIntervalSince1970: record.measured_at)
        guard (0...self.liveReadingAge).contains(now.timeIntervalSince(measured)),
              measured > (newerThan ?? account.measuredAt ?? .distantPast) else { return account }
        let limits = record.rate_limits
        guard [limits.five_hour, limits.seven_day].compactMap({ $0 }).allSatisfy(\.isValid) else { return account }
        let session = limits.five_hour?.rate(minutes: 300, now: now)
        let weekly = limits.seven_day?.rate(minutes: 10080, now: now)
        guard session != nil || weekly != nil else { return account }

        var live = UsagePoolForecast.Account(
            id: account.id, displayName: account.displayName, weekly: weekly, session: session,
            measuredAt: measured, isActive: account.isActive, isPersonal: account.isPersonal,
            calibratedCapacity: account.sizeEstimated ? nil : account.capacity, isCurrentLogin: account.isCurrentLogin)
        live.claudeAddedAt = account.claudeAddedAt
        live.claudeLimitResets = account.claudeLimitResets
        live.claudeStatusLineExpiresAt = min(
            measured.addingTimeInterval(self.liveReadingAge),
            [session?.resetsAt, weekly?.resetsAt].compactMap { $0 }.min() ?? .distantFuture)
        return live
    }

    private struct StatusLineRecord: Decodable {
        struct Limits: Decodable {
            struct Window: Decodable {
                let used_percentage: Double
                let resets_at: Double

                var isValid: Bool {
                    self.used_percentage.isFinite && (0...100).contains(self.used_percentage) && self.resets_at.isFinite
                }

                func rate(minutes: Int, now: Date) -> RateWindow? {
                    let reset = Date(timeIntervalSince1970: self.resets_at)
                    guard reset > now else { return nil }
                    return RateWindow(
                        usedPercent: self.used_percentage, windowMinutes: minutes, resetsAt: reset, resetDescription: nil)
                }
            }

            let five_hour: Window?
            let seven_day: Window?
        }

        let account_key: String
        let measured_at: Double
        let rate_limits: Limits
    }

    private struct Cache: Decodable {
        let schemaVersion: Int
        let accounts: [String: Reading]
    }
    private struct Reading: Decodable {
        let lastGood: Windows?
        let fetchedAt: Double?
        let lastAttemptAt: Double?
        let lastError: String?

        enum CodingKeys: String, CodingKey { case lastGood, fetchedAt, lastAttemptAt, lastError }
        init(from decoder: Decoder) throws {
            let container = try? decoder.container(keyedBy: CodingKeys.self)
            self.lastGood = try? container?.decodeIfPresent(Windows.self, forKey: .lastGood)
            self.fetchedAt = try? container?.decodeIfPresent(Double.self, forKey: .fetchedAt)
            self.lastAttemptAt = try? container?.decodeIfPresent(Double.self, forKey: .lastAttemptAt)
            self.lastError = try? container?.decodeIfPresent(String.self, forKey: .lastError)
        }
    }
    private struct Windows: Decodable {
        let five_hour: Window?
        let seven_day: Window?
        let scoped: [Window]?
        let fetchedAt: Double?

        enum CodingKeys: String, CodingKey { case five_hour, seven_day, scoped, fetchedAt }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.five_hour = try? container.decodeIfPresent(Window.self, forKey: .five_hour)
            self.seven_day = try? container.decodeIfPresent(Window.self, forKey: .seven_day)
            self.scoped = try? container.decodeIfPresent([Window].self, forKey: .scoped)
            self.fetchedAt = try? container.decodeIfPresent(Double.self, forKey: .fetchedAt)
        }
    }
    private struct Window: Decodable {
        let name: String?
        let pct: Double
        let resets_at: String?
        func rate(minutes: Int) -> RateWindow? {
            guard self.pct.isFinite, (0...100).contains(self.pct) else { return nil }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let reset = self.resets_at.flatMap { formatter.date(from: $0) ?? ISO8601DateFormatter().date(from: $0) }
            return RateWindow(usedPercent: self.pct, windowMinutes: minutes, resetsAt: reset, resetDescription: nil)
        }
    }
    private struct Sequence: Decodable {
        let activeAccountNumber: Int?
        let accounts: [String: Metadata]
    }
    private struct Metadata: Decodable {
        let email: String?
        let organizationUuid: String?
        let alias: String?
        let added: String?
    }
    private struct Umbrella: Decodable {
        let enabled: Bool?
        let personal: String?
    }
    private struct UmbrellaState: Decodable {
        let chosen_work: [String]?
    }
}
