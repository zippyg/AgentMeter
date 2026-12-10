import CodexBarCore
import Foundation

extension UsageStore {
    private static let claudeNoSeatHistoryKey = "claudeSwapNoSeatHistory"

    /// Read the switcher's existing cache during its normal refresh, with no extra provider polling.
    nonisolated static func readUsagePoolClaudeCache(
        home: URL = FileManager.default.homeDirectoryForCurrentUser, now: Date = Date()) -> [UsagePoolForecast.Account]
    {
        do {
            var accounts = try UsagePoolClaudeCache.accounts(home: home, now: now)
            let resets = ClaudeSwapLimitResets.cached(home: home, now: now)
            for index in accounts.indices { accounts[index].claudeLimitResets = resets[accounts[index].id] }
            return accounts
        } catch { return [] }
    }

    /// Re-reads the switcher's files whenever its state folder changes, so the active login follows a
    /// switch within a moment, and observe failures before a subsequent attempt replaces them.
    func startClaudeSwapStateWatch(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        guard self.claudeSwapStateWatcher == nil else { return }
        let reload: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in self?.queueClaudeSwapWatchRefresh(home: home) }
        }
        let root = home.appendingPathComponent(".claude-swap-backup")
        // Consolidate sequence.json, umbrella*.json, and umbrella-mode.json onto a single
        // directory watcher so ~/.claude-swap-backup is only watched once.
        self.claudeSwapStateWatcher = ClaudeSwapStateWatcher(
            directory: root,
            relatedFiles: ["umbrella.json", "umbrella-state.json", "umbrella-mode.json"]
        ) { [weak self] changedFiles in
            let modeChanged = changedFiles.isEmpty || changedFiles.contains("umbrella-mode.json")
            let stateChanged = changedFiles.isEmpty || changedFiles.contains { $0 != "umbrella-mode.json" }
            Task { @MainActor [weak self] in
                if stateChanged {
                    self?.queueClaudeSwapWatchRefresh(home: home, checkGrant: true, modeOnly: false)
                }
                if modeChanged {
                    self?.queueClaudeSwapWatchRefresh(home: home, checkGrant: false, modeOnly: true)
                }
            }
        }
        self.claudeSwapUsageWatcher = ClaudeSwapStateWatcher(
            directory: root.appendingPathComponent("cache"), filename: "usage.json", onChange: reload)
        self.claudeStatusLineWatcher = ClaudeSwapStateWatcher(
            directory: home.appendingPathComponent(".claude/usage-by-account"), filename: nil, onChange: reload)
    }

    func setClaudeSwapPopoverVisible(_ visible: Bool, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        guard self.claudeSwapPopoverVisible != visible else { return }
        self.claudeSwapPopoverVisible = visible
        guard self.claudeSwapWatchRefreshTask != nil else { return }
        self.claudeSwapWatchRefreshTask?.cancel()
        self.claudeSwapWatchRefreshTask = nil
        self.scheduleClaudeSwapWatchRefresh(home: home)
    }

    func queueClaudeSwapWatchRefresh(home: URL, checkGrant: Bool = false, modeOnly: Bool = false) {
        guard self.sessionIsActive, self.isEnabled(.claude) else { return }
        self.claudeSwapWatchNeedsReload = self.claudeSwapWatchNeedsReload || !modeOnly
        self.claudeSwapWatchNeedsMode = self.claudeSwapWatchNeedsMode || modeOnly
        self.claudeSwapWatchCheckGrant = self.claudeSwapWatchCheckGrant || checkGrant
        self.scheduleClaudeSwapWatchRefresh(home: home)
    }

    private func scheduleClaudeSwapWatchRefresh(home: URL) {
        guard self.claudeSwapWatchRefreshTask == nil else { return }
        let clock = ContinuousClock()
        let interval: Duration = self.claudeSwapPopoverVisible ? .seconds(1) : .seconds(10)
        let tolerance: Duration = self.claudeSwapPopoverVisible ? .milliseconds(100) : .seconds(1)
        let deadline = self.claudeSwapWatchLastRefresh?.advanced(by: interval) ?? clock.now
        self.claudeSwapWatchRefreshTaskID &+= 1
        let taskID = self.claudeSwapWatchRefreshTaskID
        self.claudeSwapWatchRefreshTask = Task { @MainActor [weak self] in
            if deadline > clock.now { try? await clock.sleep(until: deadline, tolerance: tolerance) }
            guard let self else { return }
            defer {
                if self.claudeSwapWatchRefreshTaskID == taskID {
                    self.claudeSwapWatchRefreshTask = nil
                }
            }
            guard !Task.isCancelled else { return }
            let reload = self.claudeSwapWatchNeedsReload
            let mode = self.claudeSwapWatchNeedsMode
            let checkGrant = self.claudeSwapWatchCheckGrant
            self.claudeSwapWatchNeedsReload = false
            self.claudeSwapWatchNeedsMode = false
            self.claudeSwapWatchCheckGrant = false
            guard self.sessionIsActive, self.isEnabled(.claude) else { return }
            self.claudeSwapWatchLastRefresh = clock.now
            let previous = self.usagePoolClaudeAccounts
            let appliedReload: Bool = if reload {
                await self.reloadUsagePoolClaudeCacheAsync(home: home, preserveOnEmpty: true)
            } else {
                false
            }
            // Compare against whatever is now published, even when a newer synchronous reload
            // superseded this read, so a login change still triggers the grant check as on main.
            let loginChanged = self.usagePoolClaudeAccounts.contains(where: { account in
                guard let prior = previous.first(where: { $0.id == account.id }) else { return true }
                return prior.claudeSignInKey != account.claudeSignInKey ||
                    prior.isCurrentLogin != account.isCurrentLogin
            })
            if Task.isCancelled {
                // Superseded (for example the popover opened): hand the cleared work to the
                // replacement task instead of dropping it.
                self.claudeSwapWatchNeedsReload = self.claudeSwapWatchNeedsReload || (reload && !appliedReload)
                self.claudeSwapWatchNeedsMode = self.claudeSwapWatchNeedsMode || mode
                if checkGrant, loginChanged, self.sessionIsActive, self.isEnabled(.claude) {
                    self.startClaudeGrantRefresh(home: home, manual: false)
                } else {
                    self.claudeSwapWatchCheckGrant = self.claudeSwapWatchCheckGrant || checkGrant
                }
                return
            }
            guard self.sessionIsActive, self.isEnabled(.claude) else { return }
            if mode { self.claudeSwapModeRevision &+= 1 }
            if checkGrant, loginChanged {
                self.startClaudeGrantRefresh(home: home, manual: false)
            }
            if self.claudeSwapWatchRefreshTaskID == taskID {
                self.claudeSwapWatchRefreshTask = nil
                if self.claudeSwapWatchNeedsReload || self.claudeSwapWatchNeedsMode {
                    self.scheduleClaudeSwapWatchRefresh(home: home)
                }
            }
        }
    }

    /// Reads claude-swap's cache and status-line JSON files off `@MainActor` before applying results.
    /// Returns `true` when the read was still current and applied.
    @discardableResult
    private func reloadUsagePoolClaudeCacheAsync(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        preserveOnEmpty: Bool = false) async -> Bool
    {
        guard self.isEnabled(.claude) else { return false }
        self.claudeSwapCacheGeneration &+= 1
        let generation = self.claudeSwapCacheGeneration
        let feed = self.claudeSwapAccounts
        let defaults = UserDefaults.standard
        let history = defaults.dictionary(forKey: Self.claudeNoSeatHistoryKey) as? [String: Date] ?? [:]
        let testDelay = self._test_claudeSwapAsyncReadDelay
        let accounts = await Task.detached(priority: .utility) {
            let now = Date()
            let statusLine = home.appendingPathComponent(".claude/usage-by-account", isDirectory: true)
            let merged = UsagePoolClaudeCache.merging(
                feed: feed, cache: Self.readUsagePoolClaudeCache(home: home, now: now), now: now,
                noSeatHistory: history) { key in
                try? Data(contentsOf: statusLine.appendingPathComponent(key + ".json"))
            }
            if let testDelay { await testDelay() }
            return merged
        }.value
        guard !Task.isCancelled,
              self.isEnabled(.claude),
              self.claudeSwapCacheGeneration == generation
        else { return false }
        self.applyReloadedUsagePoolClaudeAccounts(accounts, history: history, preserveOnEmpty: preserveOnEmpty)
        return true
    }

    func reloadUsagePoolClaudeCache(
        home: URL = FileManager.default.homeDirectoryForCurrentUser, preserveOnEmpty: Bool = false)
    {
        guard self.isEnabled(.claude) else { return }
        self.claudeSwapCacheGeneration &+= 1
        let now = Date()
        let statusLine = home.appendingPathComponent(".claude/usage-by-account", isDirectory: true)
        let defaults = UserDefaults.standard
        let history = defaults.dictionary(forKey: Self.claudeNoSeatHistoryKey) as? [String: Date] ?? [:]
        let accounts = UsagePoolClaudeCache.merging(
            feed: self.claudeSwapAccounts, cache: Self.readUsagePoolClaudeCache(home: home, now: now), now: now,
            noSeatHistory: history) { key in
            try? Data(contentsOf: statusLine.appendingPathComponent(key + ".json"))
        }
        self.applyReloadedUsagePoolClaudeAccounts(accounts, history: history, preserveOnEmpty: preserveOnEmpty)
    }

    private func applyReloadedUsagePoolClaudeAccounts(
        _ accounts: [UsagePoolForecast.Account],
        history: [String: Date],
        preserveOnEmpty: Bool)
    {
        // A watcher can fire between writes to the switcher's state files.
        guard !preserveOnEmpty || !accounts.isEmpty else { return }
        if self.usagePoolClaudeAccounts != accounts {
            let previousSignIns = Dictionary(uniqueKeysWithValues: self.usagePoolClaudeAccounts.map {
                ($0.id, $0.claudeSignInKey)
            })
            for account in accounts where previousSignIns[account.id] != .some(account.claudeSignInKey) {
                self.claudeManualRefreshReadings.removeValue(forKey: account.id)
            }
            self.usagePoolClaudeAccounts = accounts
        }
        guard !accounts.isEmpty else { return }
        var updated = [String: Date]()
        for account in accounts {
            if let key = account.claudeSignInKey, let observedAt = account.claudeNoSeatObservedAt {
                updated[key] = observedAt
            }
        }
        if updated != history { UserDefaults.standard.set(updated, forKey: Self.claudeNoSeatHistoryKey) }
    }

    private func startClaudeGrantRefresh(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        manual: Bool = ProviderInteractionContext.current == .userInitiated)
    {
        guard !SettingsStore.isRunningTests || self._test_claudeGrantRefresh != nil else { return }
        self.claudeGrantRefreshPending = true
        self.claudeGrantManualPending = self.claudeGrantManualPending || manual
        guard self.claudeGrantRefreshTask == nil else { return }
        self.claudeGrantRefreshTask = Task { [weak self] in
            while let self, self.claudeGrantRefreshPending, !Task.isCancelled {
                let manual = self.claudeGrantManualPending
                self.claudeGrantRefreshPending = false
                self.claudeGrantManualPending = false
                if let fetch = self._test_claudeGrantRefresh {
                    await fetch()
                } else {
                    await ClaudeSwapLimitResets.refresh(
                        home: home,
                        accounts: self.usagePoolClaudeAccounts,
                        manual: manual)
                    self.reloadUsagePoolClaudeCache(home: home)
                }
            }
            self?.claudeGrantRefreshTask = nil
        }
    }

    /// A present but failing feed stays separate from the CLI login's legacy provider state.
    func refreshClaudeSwapAccounts(generation: UInt64?, forceLive: Bool = false) async -> Bool {
        let clock = ContinuousClock()
        let cooldownElapsed = self.lastClaudeSwapLiveRead.map { clock.now >= $0 + .seconds(60) } ?? true
        let runLive = forceLive && cooldownElapsed
        defer {
            if runLive { self.lastClaudeSwapLiveRead = clock.now }
        }
        do {
            let accounts: [AgentMeterProviderSnapshot]? = if let fetch = self._test_claudeSwapFetch {
                try await fetch(runLive)
            } else if SettingsStore.isRunningTests {
                nil
            } else {
                try await ClaudeSwapUsage.fetch(forceLive: runLive)
            }
            guard self.isCurrentProviderRefreshGeneration(.claude, generation: generation) else { return true }
            if forceLive, accounts?.isEmpty != false {
                if !SettingsStore.isRunningTests { self.reloadUsagePoolClaudeCache(preserveOnEmpty: true) }
                if self.claudeSwapAccounts != nil || !self.usagePoolClaudeAccounts.isEmpty {
                    self.recordClaudeManualRefresh(accounts: [])
                    return true
                }
            }
            let hadFeed = self.claudeSwapAccounts != nil
            self.claudeSwapCacheGeneration &+= 1
            self.claudeSwapAccounts = accounts?.isEmpty == false ? accounts : nil
            if SettingsStore.isRunningTests {
                self.usagePoolClaudeAccounts = UsagePoolClaudeCache.merging(
                    feed: self.claudeSwapAccounts, cache: [], now: Date())
            } else {
                self.reloadUsagePoolClaudeCache()
            }
            guard let accounts = self.claudeSwapAccounts else {
                if hadFeed { self.snapshots.removeValue(forKey: .claude) }
                if forceLive { self.claudeManualRefreshReadings = [:] }
                return false
            }
            if forceLive { self.recordClaudeManualRefresh(accounts: accounts) }
            self.manualProviderReadings[.claude] = nil
            self.startClaudeGrantRefresh()
            // Only the explicitly active account may supply the single-provider icon/legacy widget.
            self.snapshots[.claude] = accounts.first { $0.isActiveCLI == true && $0.status == .ok }?
                .claudeSwapUsageSnapshot
            self.errors[.claude] = nil
            self.lastSourceLabels[.claude] = "claude-swap"
            self.failureGates[.claude]?.reset()
            self.persistWidgetSnapshot(reason: "claude-swap")
            self.persistUsageExport()
            for account in accounts where account.status == .ok {
                guard let accountKey = account.accountID else { continue }
                guard self.isCurrentProviderRefreshGeneration(.claude, generation: generation) else { return true }
                await self.recordPlanUtilizationHistorySample(
                    provider: .claude,
                    snapshot: account.claudeSwapUsageSnapshot,
                    accountKeyOverride: accountKey,
                    shouldUpdatePreferredAccountKey: false,
                    shouldAdoptUnscopedHistory: false,
                    now: account.updatedAt)
            }
            return true
        } catch {
            guard self.isCurrentProviderRefreshGeneration(.claude, generation: generation) else { return true }
            guard !Task.isCancelled else { return true }
            if forceLive {
                if !SettingsStore.isRunningTests { self.reloadUsagePoolClaudeCache(preserveOnEmpty: true) }
                self.recordClaudeManualRefresh(accounts: [])
                if self.claudeSwapAccounts != nil || !self.usagePoolClaudeAccounts.isEmpty { return true }
            }
            let now = Date()
            let message = "claude-swap feed unavailable. Retry refresh."
            self.claudeSwapCacheGeneration &+= 1
            self.claudeSwapAccounts = self.claudeSwapAccounts?.map {
                $0.withStatus(
                    $0.status == .unavailable ? .unavailable : .stale,
                    staleAfter: now,
                    lastError: message,
                    clearCLIActivity: true)
            } ?? [AgentMeterProviderSnapshot(
                id: "claude:cswap:unavailable",
                displayName: "Claude",
                providerID: "claude",
                windows: [],
                source: AgentMeterSourceDescriptor(confidence: .local, label: "claude-swap"),
                status: .error,
                updatedAt: now,
                staleAfter: now,
                lastError: message)]
            if !SettingsStore.isRunningTests { self.reloadUsagePoolClaudeCache() }
            self.snapshots.removeValue(forKey: .claude)
            self.errors[.claude] = message
            self.persistWidgetSnapshot(reason: "claude-swap-error")
            return true
        }
    }

    private func recordClaudeManualRefresh(accounts: [AgentMeterProviderSnapshot]) {
        let feed = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        var readings = Dictionary(uniqueKeysWithValues: self.usagePoolClaudeAccounts.map { account in
            let refreshed = feed[account.id]?.claudeLiveRefreshSucceeded == true
            return (account.id, UsageRefreshReading(measuredAt: account.measuredAt, isCached: !refreshed))
        })
        for account in accounts where readings[account.id] == nil {
            readings[account.id] = UsageRefreshReading(
                measuredAt: account.claudeSwapReading?.measuredAt, isCached: account.claudeLiveRefreshSucceeded != true)
        }
        self.claudeManualRefreshReadings = readings
    }

    func claudeManualRefreshText(for id: String, measuredAt: Date?, now: Date) -> String? {
        self.claudeManualRefreshReadings[id]?.text(for: measuredAt, now: now)
    }

    func claudeSwapSnapshot(_ snapshot: AgentMeterSnapshot, nextRefreshAt: Date?) -> AgentMeterSnapshot {
        guard self.enabledProvidersForDisplay().contains(.claude), let accounts = self.claudeSwapAccounts else {
            return snapshot
        }
        return AgentMeterSnapshot(
            snapshotSequence: snapshot.snapshotSequence,
            generatedAt: snapshot.generatedAt,
            producer: snapshot.producer,
            providers: snapshot.providers.filter { $0.usageProviderID != "claude" } + accounts.map {
                $0.withStatus($0.status, nextRefreshAt: nextRefreshAt, lastError: $0.lastError)
            })
    }
}
