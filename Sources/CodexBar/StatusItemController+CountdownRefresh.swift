import CodexBarCore
import Foundation

extension StatusItemController {
    private nonisolated static let menuBarCountdownRefreshEpsilon: TimeInterval = 0.05
    nonisolated static let closedPoolRefreshCeiling: TimeInterval = 900
    nonisolated static let closedPoolRefreshMaxDelay: TimeInterval = 60

    func scheduleMenuBarCountdownRefreshIfNeeded(now: Date = .init()) {
        self.menuBarCountdownRefreshTask?.cancel()
        self.menuBarCountdownRefreshTask = nil

        let legacyCountdown = self.settings.menuBarShowsBrandIconWithPercent &&
            self.settings.menuBarDisplayMode == .resetTime && self.settings.resetTimeDisplayStyle == .countdown
        let claude = self.usagePoolPresentation.accounts
        let hasPool = !claude.isEmpty || !self.usagePoolPresentation.model.results.isEmpty
            || self.usagePoolPresentation.codexAccounts.count > 1
        let isPopoverOpen = self.usagePoolPanel?.isShown == true
        let colab = isPopoverOpen ? self.usagePoolPresentation.colabUsage : nil
        let colabDelay = [colab?.reading?.freshUntil, colab?.session?.expiresAt].compactMap { $0 }
            .filter { $0 >= now }.min().map { $0.timeIntervalSince(now) + Self.menuBarCountdownRefreshEpsilon }
        guard legacyCountdown || hasPool || colabDelay != nil else { return }

        let resetDates = self.menuBarCountdownProviders().compactMap { provider in
            self.menuBarMetricWindow(
                for: provider,
                snapshot: self.store.snapshot(for: provider))?.resetsAt
        }
        let legacyDelay = legacyCountdown ? Self.menuBarCountdownRefreshDelay(resetDates: resetDates, now: now) : nil
        let allAccounts = claude + self.usagePoolPresentation.codexAccounts
        let poolDelay: TimeInterval? = if !hasPool {
            nil
        } else if isPopoverOpen {
            Self.usagePoolRefreshDelay(accounts: allAccounts, now: now)
        } else {
            // Main refreshes at least once a minute while closed; forecasts, tooltips and alert
            // windows depend on the clock, not just on the listed deadlines.
            min(Self.closedPoolRefreshMaxDelay,
                Self.closedUsagePoolRefreshDelay(presentation: self.usagePoolPresentation, now: now))
        }
        guard let delay = [legacyDelay, poolDelay, colabDelay].compactMap({ $0 }).min() else { return }

        // Never wake later than a deadline (or main's 60s cadence): when coalescing a longer wait,
        // subtract the tolerance from the target sleep so the OS wakes inside [delay - tol, delay].
        let sleepDelay: TimeInterval
        let tolerance: Duration
        if legacyDelay == delay || delay <= 60 {
            sleepDelay = delay
            tolerance = .milliseconds(100)
        } else {
            let tolSeconds = min(15, delay * 0.05)
            sleepDelay = max(Self.menuBarCountdownRefreshEpsilon, delay - tolSeconds)
            tolerance = .seconds(tolSeconds)
        }

        // Countdown labels and forecast deadlines can change without a new provider sample.
        self.menuBarCountdownRefreshTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(sleepDelay), tolerance: tolerance)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.menuBarCountdownRefreshTask = nil
            self.refreshUsagePoolPresentation()
            self.updateIcons()
        }
    }

    nonisolated static func usagePoolRefreshDelay(accounts: [UsagePoolForecast.Account], now: Date) -> TimeInterval {
        let nextReset = accounts.flatMap { account in
            [account.session?.resetsAt, account.weekly?.resetsAt, account.claudeStatusLineExpiresAt].compactMap { $0 }
        }.filter { $0 > now }.map { $0.timeIntervalSince(now) + Self.menuBarCountdownRefreshEpsilon }.min()
        return min(60, nextReset ?? 60)
    }

    /// Computes the closed-popover sleep interval from the full pool presentation, covering every
    /// account reset, staleness transition, inactive Codex seat credit, Claude banked grant,
    /// forecast/Agy/switcher deadline, and local/London midnight rollover.
    @MainActor
    static func closedUsagePoolRefreshDelay(
        presentation: UsagePoolPresentation,
        now: Date,
        calendar: Calendar = .current)
        -> TimeInterval
    {
        let accounts = presentation.accounts + presentation.codexAccounts
        var additionalCreditExpiries: [Date] = []
        for model in presentation.codexModels.values {
            for credit in model.availableResets {
                if let expiry = credit.expiresAt {
                    additionalCreditExpiries.append(expiry)
                }
            }
        }
        var claudeGrantExpiries: [Date] = []
        var claudeGrantStarts: [Date] = []
        for account in presentation.accounts {
            if let grants = presentation.model.claudeResets(account)?.grants {
                for grant in grants where grant.resetsLeft > 0 {
                    if let expiry = grant.expiresAt {
                        claudeGrantExpiries.append(expiry)
                    }
                    if let rawStart = grant.startsAt,
                       let start = FastISO8601Timestamp.parseDate(rawStart) ?? ISO8601DateFormatter().date(from: rawStart)
                    {
                        claudeGrantStarts.append(start)
                    }
                }
            }
        }
        var additionalDeadlines: [Date] = []
        if let nextAction = presentation.model.nextAction?.at {
            additionalDeadlines.append(nextAction)
        }
        for result in presentation.model.results where result.provider == .codex {
            for redemption in result.redemptions {
                additionalDeadlines.append(redemption.at)
            }
        }
        if let agy = presentation.agyUsage {
            if let readAt = agy.readAt {
                additionalDeadlines.append(readAt.addingTimeInterval(30 * 60))
            }
            if let fiveHour = agy.windows?.fiveHour?.resetsAt {
                additionalDeadlines.append(fiveHour)
            }
            if let weekly = agy.windows?.weekly?.resetsAt {
                additionalDeadlines.append(weekly)
            }
        }
        if let mode = presentation.claudeMode() {
            if let nextResetAt = mode.nextResetAt {
                additionalDeadlines.append(Date(timeIntervalSince1970: nextResetAt))
            }
            additionalDeadlines.append(Date(timeIntervalSince1970: mode.updatedAt + 900))
        }
        return Self.closedUsagePoolRefreshDelay(
            accounts: accounts,
            resetCredits: presentation.model.resetCredits,
            additionalCreditExpiries: additionalCreditExpiries,
            claudeGrantExpiries: claudeGrantExpiries,
            claudeGrantStarts: claudeGrantStarts,
            additionalDeadlines: additionalDeadlines,
            now: now,
            calendar: calendar)
    }

    /// When the popover is closed, wake at the earliest reset, status-line expiry, staleness
    /// transition, Claude grant / Codex credit alert threshold, or midnight rollover, capped at 15 min.
    nonisolated static func closedUsagePoolRefreshDelay(
        accounts: [UsagePoolForecast.Account],
        resetCredits: CodexResetCredits?,
        additionalCreditExpiries: [Date] = [],
        claudeGrantExpiries: [Date] = [],
        claudeGrantStarts: [Date] = [],
        additionalDeadlines: [Date] = [],
        now: Date,
        calendar: Calendar = .current)
        -> TimeInterval
    {
        var earliest = Self.closedPoolRefreshCeiling
        func consider(_ date: Date?) {
            guard let date, date > now else { return }
            earliest = min(earliest, date.timeIntervalSince(now) + Self.menuBarCountdownRefreshEpsilon)
        }
        func considerExpiryBoundaries(_ expiry: Date) {
            guard expiry > now else { return }
            consider(expiry.addingTimeInterval(-86400))
            consider(expiry.addingTimeInterval(-4 * 3600))
            consider(expiry.addingTimeInterval(-300))
            consider(expiry)
        }

        for account in accounts {
            consider(account.session?.resetsAt)
            consider(account.weekly?.resetsAt)
            consider(account.claudeStatusLineExpiresAt)
            if let measuredAt = account.measuredAt {
                consider(measuredAt.addingTimeInterval(UsagePoolFleet.staleAfter))
            }
            consider(UsagePoolViewModel.paceStartDate(account, now: now))
        }
        if let credits = resetCredits?.credits {
            for credit in credits where credit.status == "available" {
                if let expiry = credit.expiresAt {
                    considerExpiryBoundaries(expiry)
                }
            }
        }
        for expiry in additionalCreditExpiries {
            considerExpiryBoundaries(expiry)
        }
        for expiry in claudeGrantExpiries {
            considerExpiryBoundaries(expiry)
        }
        for start in claudeGrantStarts {
            consider(start)
        }
        for deadline in additionalDeadlines {
            consider(deadline)
        }

        // Catch local midnight (Codex overflow expiry and tooltip Today/Tomorrow rollover)
        // and London midnight (PoolAlertPlanner daily counter reset and expiry wording).
        consider(calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)))
        var london = Calendar(identifier: .gregorian)
        if let londonTZ = TimeZone(identifier: "Europe/London") {
            london.timeZone = londonTZ
            consider(london.date(byAdding: .day, value: 1, to: london.startOfDay(for: now)))
        }

        return max(Self.menuBarCountdownRefreshEpsilon, earliest)
    }

    nonisolated static func menuBarCountdownRefreshDelay(
        resetDates: [Date],
        now: Date)
        -> TimeInterval?
    {
        resetDates.compactMap { resetDate -> TimeInterval? in
            let remaining = resetDate.timeIntervalSince(now)
            guard remaining > 0 else { return nil }
            let displayedMinutes = ceil(remaining / 60)
            let nextBoundaryRemaining = max(0, displayedMinutes - 1) * 60
            return max(
                self.menuBarCountdownRefreshEpsilon,
                remaining - nextBoundaryRemaining + self.menuBarCountdownRefreshEpsilon)
        }.min()
    }

    private func menuBarCountdownProviders() -> [UsageProvider] {
        if self.shouldMergeIcons {
            return [self.primaryProviderForUnifiedIcon()]
        }
        return UsageProvider.allCases.filter(self.isVisible)
    }

    #if DEBUG
    func _test_isMenuBarCountdownRefreshScheduled() -> Bool {
        self.menuBarCountdownRefreshTask != nil
    }
    #endif
}
