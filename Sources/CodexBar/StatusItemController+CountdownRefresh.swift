import CodexBarCore
import Foundation

extension StatusItemController {
    private nonisolated static let menuBarCountdownRefreshEpsilon: TimeInterval = 0.05
    nonisolated static let closedPoolRefreshCeiling: TimeInterval = 900

    func scheduleMenuBarCountdownRefreshIfNeeded(now: Date = .init()) {
        self.menuBarCountdownRefreshTask?.cancel()
        self.menuBarCountdownRefreshTask = nil

        let legacyCountdown = self.settings.menuBarShowsBrandIconWithPercent &&
            self.settings.menuBarDisplayMode == .resetTime && self.settings.resetTimeDisplayStyle == .countdown
        let claude = self.usagePoolPresentation.accounts
        let hasPool = !claude.isEmpty || !self.usagePoolPresentation.model.results.isEmpty
            || self.usagePoolPresentation.codexAccounts.count > 1
        guard legacyCountdown || hasPool else { return }

        let resetDates = self.menuBarCountdownProviders().compactMap { provider in
            self.menuBarMetricWindow(
                for: provider,
                snapshot: self.store.snapshot(for: provider))?.resetsAt
        }
        let legacyDelay = legacyCountdown ? Self.menuBarCountdownRefreshDelay(resetDates: resetDates, now: now) : nil
        let isPopoverOpen = self.usagePoolPanel?.isShown == true
        let allAccounts = claude + self.usagePoolPresentation.codexAccounts
        let poolDelay: TimeInterval? = if !hasPool {
            nil
        } else if isPopoverOpen {
            Self.usagePoolRefreshDelay(accounts: allAccounts, now: now)
        } else {
            Self.closedUsagePoolRefreshDelay(
                accounts: allAccounts,
                resetCredits: self.usagePoolPresentation.model.resetCredits,
                now: now)
        }
        guard let delay = [legacyDelay, poolDelay].compactMap({ $0 }).min() else { return }

        let tolerance: Duration = if legacyDelay == delay {
            .milliseconds(100)
        } else if delay >= 60 {
            .seconds(min(15, delay * 0.05))
        } else {
            .milliseconds(100)
        }

        // Countdown labels and forecast deadlines can change without a new provider sample.
        self.menuBarCountdownRefreshTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay), tolerance: tolerance)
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

    /// When the popover is closed, nothing updates every minute unless a reset, status-line expiry,
    /// or banked Codex credit alert threshold is due. Sleep until the next event, capped at 15 min.
    nonisolated static func closedUsagePoolRefreshDelay(
        accounts: [UsagePoolForecast.Account],
        resetCredits: CodexResetCredits?,
        now: Date)
        -> TimeInterval
    {
        var earliest = Self.closedPoolRefreshCeiling
        for account in accounts {
            for date in [account.session?.resetsAt, account.weekly?.resetsAt, account.claudeStatusLineExpiresAt] {
                guard let date, date > now else { continue }
                earliest = min(earliest, date.timeIntervalSince(now) + Self.menuBarCountdownRefreshEpsilon)
            }
        }
        if let credits = resetCredits?.credits {
            for credit in credits where credit.status == "available" {
                guard let expiry = credit.expiresAt, expiry > now else { continue }
                for boundary in [
                    expiry.addingTimeInterval(-86400),
                    expiry.addingTimeInterval(-4 * 3600),
                    expiry.addingTimeInterval(-300),
                    expiry,
                ] where boundary > now {
                    earliest = min(earliest, boundary.timeIntervalSince(now) + Self.menuBarCountdownRefreshEpsilon)
                }
            }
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
