import Foundation

/// Merges local Claude account data without polling or switching accounts.
public enum UsagePoolClaudeCache {
    package static let liveReadingAge: TimeInterval = 600

    public enum CacheError: Error { case invalidCache }

    package static func accounts(home: URL, now: Date) throws -> [UsagePoolForecast.Account] {
        let root = home.appendingPathComponent(".claude-swap-backup")
        return try self.accounts(
            usage: (try? Data(contentsOf: root.appendingPathComponent("cache/usage.json")))
                ?? Data(#"{"schemaVersion":2,"accounts":{}}"#.utf8),
            sequence: Data(contentsOf: root.appendingPathComponent("sequence.json")),
            umbrella: (try? Data(contentsOf: root.appendingPathComponent("umbrella.json")))
                ?? Data(#"{"enabled":false}"#.utf8),
            umbrellaState: try? Data(contentsOf: root.appendingPathComponent("umbrella-state.json")),
            now: now)
    }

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
            let cached = cache.accounts[String(slot)]
            // Older cache schemas can omit identity. When present it must match the roster.
            let reading: Reading? = cached.flatMap { row in
                if let email = row.email, email != metadata?.email ||
                    (row.organizationUuid ?? "") != (metadata?.organizationUuid ?? "") { return nil }
                return row
            }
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
            account.claudeLastAttempt = reading?.attempt
            account.claudeScopedMeasuredAt = scoped.isEmpty ? nil : measuredAt
            account.updateClaudeResetState(now: now)
            account.claudeStatusLineAccountKey = ClaudeSwapUsage.statusLineAccountKey(
                email: metadata?.email, organization: metadata?.organizationUuid)
            account.claudeAddedAt = metadata?.added.flatMap {
                try? Date($0, strategy: .iso8601)
            }
            account.claudeSignInKey = account.claudeStatusLineAccountKey.map {
                ClaudeSwapUsage.signInKey(accountKey: $0, uuid: metadata?.uuid, added: metadata?.added)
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
        noSeatHistory: [String: Date] = [:],
        statusLineUsage: (String) -> Data? = { _ in nil }) -> [UsagePoolForecast.Account]
    {
        guard let feed, feed.contains(where: { $0.accountID != nil }) else {
            return cache.map {
                self.withStatusLine(
                    self.classify($0, history: noSeatHistory, now: now),
                    now: now,
                    read: statusLineUsage)
            }
        }
        let cachedAccounts = Dictionary(uniqueKeysWithValues: cache.map { ($0.id, $0) })
        return feed.compactMap { snapshot in
            guard let id = snapshot.accountID else { return nil }
            let cached = cachedAccounts[snapshot.id]
            let feedKey = snapshot.claudeSwapReading?.accountKey
            if let cached, let rosterKey = cached.claudeStatusLineAccountKey, let feedKey, rosterKey != feedKey {
                return self.withStatusLine(
                    self.classify(cached, history: noSeatHistory, now: now), now: now, read: statusLineUsage)
            }
            let measuredAt = snapshot.claudeSwapReading?.measuredAt
            let difference = measuredAt.flatMap { date in cached?.measuredAt?.timeIntervalSince(date) }
            // The JSON feed rounds its timestamp to seconds.
            let cacheIsNewer = difference.map { $0 > 1 } == true
            let feedAttempt = snapshot.claudeSwapReading?.attempt
            let cacheAttempt = cached?.claudeLastAttempt
            let attempt = if let cacheAttempt, feedAttempt == nil || cacheIsNewer ||
                (feedAttempt?.at == nil && feedAttempt?.outcome == cacheAttempt.outcome) ||
                (cacheAttempt.at ?? .distantPast) > (feedAttempt?.at ?? .distantFuture)
            {
                cacheAttempt
            } else {
                feedAttempt
            }
            let sameReading = difference.map { abs($0) <= 1 } == true
            let useCache = snapshot.windows.isEmpty || (cached?.measuredAt.map {
                $0 > (measuredAt ?? .distantPast)
            } == true && (cached?.session != nil || cached?.weekly != nil || cached?.scoped.isEmpty == false))
            let feedFailure = snapshot.claudeSwapReading?.failure
            let failure = feedFailure == .disabled ? .disabled
                : attempt?.outcome == .success ? nil
                : attempt == cacheAttempt ? cached?.claudeReadFailure
                : feedFailure ?? (sameReading || useCache ? cached?.claudeReadFailure : nil)
            let usage = snapshot.claudeSwapLastGoodSnapshot
            let feedScoped = usage.extraRateWindows ?? []
            let useCachedScopes = cached?.scoped.isEmpty == false && (feedScoped.isEmpty ||
                (cached?.claudeScopedMeasuredAt ?? .distantPast) > (measuredAt ?? .distantPast))
            let name = cached?.displayName ?? snapshot.accountDisplayHint ?? "Account " + id.dropFirst("cswap:".count)
            let feedUnavailable = snapshot.lastError != nil || snapshot.status == .unavailable
                || snapshot.status == .error
            let unavailable = failure != nil || (cacheIsNewer ? cached?.refusedSince != nil : feedUnavailable)
            var account = UsagePoolForecast.Account(
                id: snapshot.id,
                displayName: name,
                weekly: useCache ? cached?.weekly : usage.secondary,
                session: useCache ? cached?.session : usage.primary,
                scoped: useCachedScopes ? cached?.scoped ?? [] : feedScoped,
                measuredAt: useCache ? cached?.measuredAt : measuredAt,
                refusedSince: unavailable ? cached?.refusedSince ?? now : nil,
                isActive: cached?.isActive ?? false,
                isPersonal: cached?.isPersonal ?? false,
                calibratedCapacity: cached.flatMap { $0.sizeEstimated ? nil : $0.capacity },
                isRateLimited: failure == .rateLimited,
                isCurrentLogin: cached?.isCurrentLogin ?? snapshot.isActiveCLI)
            account.claudeReadFailure = failure
            account.claudeLastAttempt = attempt
            account.claudeScopedMeasuredAt = account.scoped.isEmpty ? nil
                : useCachedScopes ? cached?.claudeScopedMeasuredAt : measuredAt
            account.updateClaudeResetState(now: now)
            account.claudeLimitResets = cached?.claudeLimitResets
            account.claudeAddedAt = cached?.claudeAddedAt
            account.claudeStatusLineAccountKey = cached?.claudeStatusLineAccountKey ?? feedKey
            account.claudeSignInKey = cached?.claudeSignInKey ?? feedKey
            return self.withStatusLine(
                self.classify(account, history: noSeatHistory, now: now), now: now, read: statusLineUsage)
        }
    }

    private static func classify(
        _ account: UsagePoolForecast.Account, history: [String: Date], now: Date) -> UsagePoolForecast.Account
    {
        var account = account
        let observed = account.claudeSignInKey.flatMap { history[$0] }
        let attempt = account.claudeLastAttempt
        switch attempt?.outcome {
        case .signInNeeded, .disabled:
            account.claudeNoSeatObservedAt = observed
        case .success:
            if let observed, let readAt = account.measuredAt ?? attempt?.at, readAt <= observed {
                account.claudeNoSeatObservedAt = observed
                account.claudeReadFailure = .noSeat
            }
        case .noSeat:
            let stillSeatless = observed.flatMap { date in
                account.measuredAt.map { $0 > date } == true ? nil : date
            }
            account.claudeNoSeatObservedAt = stillSeatless ?? attempt?.at ?? now
        case .rateLimited, .failed, nil:
            if let observed, account.measuredAt.map({ $0 > observed }) != true {
                account.claudeNoSeatObservedAt = observed
                account.claudeReadFailure = .noSeat
            }
        }
        return account
    }

    private static func withStatusLine(
        _ account: UsagePoolForecast.Account, now: Date, read: (String) -> Data?)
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
        guard measured <= now, measured > (account.measuredAt ?? .distantPast) else { return account }
        let limits = record.rate_limits
        guard [limits.five_hour, limits.seven_day].compactMap({ $0 }).allSatisfy(\.isValid) else { return account }
        let session = limits.five_hour?.rate(minutes: 300)
        let weekly = limits.seven_day?.rate(minutes: 10080)
        guard session != nil || weekly != nil else { return account }

        var live = UsagePoolForecast.Account(
            id: account.id, displayName: account.displayName, weekly: weekly, session: session, scoped: account.scoped,
            measuredAt: measured, isActive: account.isActive, isPersonal: account.isPersonal,
            calibratedCapacity: account.sizeEstimated ? nil : account.capacity, isCurrentLogin: account.isCurrentLogin)
        live.claudeLastAttempt = account.claudeLastAttempt
        live.claudeScopedMeasuredAt = account.claudeScopedMeasuredAt
        live.claudeSignInKey = account.claudeSignInKey
        live.claudeStatusLineAccountKey = account.claudeStatusLineAccountKey
        live.updateClaudeResetState(now: now)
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

                func rate(minutes: Int) -> RateWindow {
                    return RateWindow(
                        usedPercent: self.used_percentage, windowMinutes: minutes,
                        resetsAt: Date(timeIntervalSince1970: self.resets_at), resetDescription: nil)
                }
            }

            let five_hour: Window?
            let seven_day: Window?
        }

        let account_key: String
        let measured_at: Double
        let rate_limits: Limits
    }

    static func sharedAttempt(home: URL, slot: String, email: String, organization: String) -> ClaudeSwapUsage
    .Attempt? {
        let file = home.appendingPathComponent(".claude-swap-backup/cache/usage.json")
        guard let data = try? Data(contentsOf: file), data.count <= 2 * 1024 * 1024,
              let cache = try? JSONDecoder().decode(Cache.self, from: data), [1, 2].contains(cache.schemaVersion),
              let row = cache.accounts[slot], row.email == email,
              (row.organizationUuid ?? "") == organization else { return nil }
        return row.attempt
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
        let backoffUntil: Double?
        let claimUntil: Double?
        let heldUntil: Double?
        let email: String?
        let organizationUuid: String?

        var attempt: ClaudeSwapUsage.Attempt? {
            let at = self.lastAttemptAt.flatMap(Self.date)
            let succeeded = (self.lastError ?? "").isEmpty && self.lastGood != nil
            let retryAt = [self.backoffUntil, self.claimUntil, self.heldUntil].compactMap { $0.flatMap(Self.date) }
                .max()
            guard at != nil || self.lastError != nil || succeeded || retryAt != nil else { return nil }
            return ClaudeSwapUsage.Attempt(
                at: at ?? (succeeded ? self.fetchedAt.flatMap(Self.date) : nil),
                outcome: succeeded ? .success : .init(.init(status: nil, error: self.lastError)),
                retryAt: retryAt)
        }

        private static func date(_ epoch: Double) -> Date? {
            epoch.isFinite && epoch > 0 ? Date(timeIntervalSince1970: epoch) : nil
        }

        enum CodingKeys: String, CodingKey {
            case lastGood, fetchedAt, lastAttemptAt, lastError, backoffUntil, claimUntil, heldUntil, email,
                 organizationUuid
        }

        init(from decoder: Decoder) throws {
            let container = try? decoder.container(keyedBy: CodingKeys.self)
            self.lastGood = try? container?.decodeIfPresent(Windows.self, forKey: .lastGood)
            self.fetchedAt = try? container?.decodeIfPresent(Double.self, forKey: .fetchedAt)
            self.lastAttemptAt = try? container?.decodeIfPresent(Double.self, forKey: .lastAttemptAt)
            self.lastError = try? container?.decodeIfPresent(String.self, forKey: .lastError)
            self.backoffUntil = try? container?.decodeIfPresent(Double.self, forKey: .backoffUntil)
            self.claimUntil = try? container?.decodeIfPresent(Double.self, forKey: .claimUntil)
            self.heldUntil = try? container?.decodeIfPresent(Double.self, forKey: .heldUntil)
            self.email = try? container?.decodeIfPresent(String.self, forKey: .email)
            self.organizationUuid = try? container?.decodeIfPresent(String.self, forKey: .organizationUuid)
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
        let uuid: String?
    }
    private struct Umbrella: Decodable {
        let enabled: Bool?
        let personal: String?
    }
    private struct UmbrellaState: Decodable {
        let chosen_work: [String]?
    }
}
