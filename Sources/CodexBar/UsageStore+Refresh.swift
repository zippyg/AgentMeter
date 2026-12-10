import CodexBarCore
import Foundation

extension UsageStore {
    private struct ProviderRefreshOutcomeContext {
        let generation: UInt64
        let codexExpectedGuard: CodexAccountScopedRefreshGuard?
        let tokenAccount: ProviderTokenAccount?
        let priorTokenAccountSnapshot: TokenAccountUsageSnapshot?
        let claudeCredentialsChanged: Bool
        let shouldConsumeClaudeKeychainFingerprint: Bool
    }

    func refreshForSettingsChange() async {
        guard self.sessionIsActive else { return }
        await self.runRefresh(
            startupConnectivityRetryAttempt: nil,
            coalesceProviderRefreshesOverride: false)
    }

    func prepareRefreshState(for provider: UsageProvider? = nil) {
        guard provider == nil || provider == .codex else { return }
        _ = self.settings.persistResolvedCodexActiveSourceCorrectionIfNeeded()
    }

    /// Force refresh Augment session (called from UI button)
    func forceRefreshAugmentSession() async {
        await self.performRuntimeAction(.forceSessionRefresh, for: .augment)
    }

    private func providerRefreshSpec(_ provider: UsageProvider) async -> ProviderSpec? {
        if let override = self._test_providerRefreshOverride {
            await override(provider)
            return nil
        }
        return self.providerSpecs[provider]
    }

    func refreshProvider(
        _ provider: UsageProvider,
        allowDisabled: Bool = false,
        coalesceIfRefreshing: Bool = false,
        forceClaudeLive: Bool = false) async
    {
        guard !Task.isCancelled, self.sessionIsActive else { return }
        while let states = self.providerRefreshTasks[provider],
              let latestGeneration = self.latestProviderRefreshGenerations[provider],
              let existingState = states.last(where: { $0.generation == latestGeneration }),
              !forceClaudeLive, coalesceIfRefreshing || existingState.forceClaudeLive
        {
            await self.waitForProviderRefresh(provider, state: existingState)
            if Task.isCancelled { return }
            if existingState.shouldRetry {
                self.removeProviderRefreshTask(provider, state: existingState)
                continue
            }
            return
        }

        self.providerRefreshTaskGeneration &+= 1
        let generation = self.providerRefreshTaskGeneration
        let predecessorStates = self.providerRefreshTasks[provider] ?? []
        for predecessorState in predecessorStates {
            predecessorState.cancelTask()
        }
        self.latestProviderRefreshGenerations[provider] = generation
        let state = ProviderRefreshTaskState(generation: generation, forceClaudeLive: forceClaudeLive)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            var snapshotUpdatedAtBeforeRefresh: Date?
            var didStartRefresh = false
            for predecessorState in predecessorStates {
                await predecessorState.waitForTaskCompletion()
            }
            if !Task.isCancelled,
               self.sessionIsActive,
               self.isCurrentProviderRefreshGeneration(provider, generation: generation)
            {
                snapshotUpdatedAtBeforeRefresh = self.snapshot(for: provider)?.updatedAt
                didStartRefresh = true
                await self.refreshProviderTracked(
                    provider,
                    allowDisabled: allowDisabled,
                    generation: generation,
                    forceClaudeLive: forceClaudeLive)
            }
            let publishedNewSnapshot = didStartRefresh &&
                self.snapshot(for: provider)?.updatedAt != snapshotUpdatedAtBeforeRefresh
            let retryRequired = Task.isCancelled && !publishedNewSnapshot
            self.providerRefreshDidComplete(provider, state: state, retryRequired: retryRequired)
        }
        state.install(task: task)
        self.providerRefreshTasks[provider, default: []].append(state)
        await self.waitForProviderRefresh(provider, state: state)
    }

    private func waitForProviderRefresh(_ provider: UsageProvider, state: ProviderRefreshTaskState) async {
        self.providerRefreshWaiterGeneration &+= 1
        let waiterID = self.providerRefreshWaiterGeneration
        guard let task = state.addWaiter(waiterID) else { return }
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            state.cancelWaiter(waiterID)
        }
        state.finishWaiter(waiterID)
        if state.canRemove {
            self.scheduleProviderRefreshTaskRemoval(provider, state: state)
        }
    }

    private func providerRefreshDidComplete(
        _ provider: UsageProvider,
        state: ProviderRefreshTaskState,
        retryRequired: Bool)
    {
        state.markCompleted(retryRequired: retryRequired)
        self.scheduleProviderRefreshTaskRemoval(provider, state: state)
    }

    private func removeProviderRefreshTask(_ provider: UsageProvider, state: ProviderRefreshTaskState) {
        guard var states = self.providerRefreshTasks[provider] else { return }
        states.removeAll { $0 === state }
        if states.isEmpty {
            self.providerRefreshTasks.removeValue(forKey: provider)
        } else {
            self.providerRefreshTasks[provider] = states
        }
    }

    private func scheduleProviderRefreshTaskRemoval(_ provider: UsageProvider, state: ProviderRefreshTaskState) {
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self,
                  self.providerRefreshTasks[provider]?.contains(where: { $0 === state }) == true,
                  state.canRemove
            else {
                return
            }
            self.removeProviderRefreshTask(provider, state: state)
        }
    }

    func isCurrentProviderRefreshGeneration(_ provider: UsageProvider, generation: UInt64?) -> Bool {
        guard let generation else { return true }
        return self.latestProviderRefreshGenerations[provider] == generation
    }

    private func refreshProviderTracked(
        _ provider: UsageProvider,
        allowDisabled: Bool,
        generation: UInt64,
        forceClaudeLive: Bool) async
    {
        self.providerRefreshCounts[provider, default: 0] += 1
        self.refreshingProviders.insert(provider)
        defer {
            let remaining = max(0, self.providerRefreshCounts[provider, default: 1] - 1)
            if remaining == 0 {
                self.providerRefreshCounts.removeValue(forKey: provider)
                self.refreshingProviders.remove(provider)
            } else {
                self.providerRefreshCounts[provider] = remaining
            }
        }
        await self.refreshProviderNow(
            provider,
            allowDisabled: allowDisabled,
            generation: generation,
            forceClaudeLive: forceClaudeLive)
    }

    private func refreshProviderNow(
        _ provider: UsageProvider,
        allowDisabled: Bool,
        generation: UInt64,
        forceClaudeLive: Bool) async
    {
        self.prepareRefreshState(for: provider)
        guard self.sessionIsActive else { return }
        guard let spec = await self.providerRefreshSpec(provider) else { return }
        guard self.sessionIsActive,
              self.isCurrentProviderRefreshGeneration(provider, generation: generation)
        else { return }
        let codexExpectedGuard = provider == .codex ? self.freshCodexAccountScopedRefreshGuard() : nil

        if !spec.isEnabled(), !allowDisabled {
            await self.clearDisabledProviderRefreshState(provider)
            return
        }

        if provider == .claude, await self.refreshClaudeSwapAccounts(generation: generation, forceLive: forceClaudeLive) {
            return
        }

        if provider == .codex, self.shouldFetchAllCodexVisibleAccounts() {
            await self.refreshCodexVisibleAccountsForMenu(generation: generation)
            return
        } else if provider == .codex {
            self.codexAccountSnapshots = []
        }

        if provider == .kilo, self.shouldFanOutKiloScopes() {
            await self.refreshKiloScopes(generation: generation)
            guard self.isCurrentProviderRefreshGeneration(provider, generation: generation) else { return }
            // Continue to also fetch the personal snapshot through the regular path
            // so the existing single-card render keeps working when only personal is shown.
            // The presence of multi-element kiloScopeSnapshots triggers stacked rendering.
        } else if provider == .kilo {
            await MainActor.run { self.kiloScopeSnapshots = [] }
        }

        let tokenAccount = self.settings.selectedTokenAccount(for: provider)
        let priorTokenAccountSnapshot = self.tokenAccountSnapshot(provider: provider, account: tokenAccount)
        if provider == .claude, tokenAccount != nil || self.accountSnapshots[provider]?.isEmpty == false {
            if let priorTokenAccountSnapshot, let snapshot = priorTokenAccountSnapshot.snapshot {
                self.snapshots[provider] = snapshot
                self.lastSourceLabels[provider] = priorTokenAccountSnapshot.sourceLabel
            } else {
                self.snapshots.removeValue(forKey: provider)
                self.lastKnownResetSnapshots.removeValue(forKey: provider)
                self.lastSourceLabels.removeValue(forKey: provider)
            }
        }
        let tokenAccounts = self.tokenAccounts(for: provider)
        if self.shouldFetchAllTokenAccounts(provider: provider, accounts: tokenAccounts) {
            await self.refreshTokenAccounts(
                provider: provider,
                accounts: tokenAccounts,
                generation: generation)
            return
        } else {
            _ = await MainActor.run {
                self.accountSnapshots.removeValue(forKey: provider)
            }
        }

        let claudeAuthStateBeforeFetch = provider == .claude
            ? await Self.captureClaudeRefreshAuthState(invalidateCredentialsFile: true)
            : nil
        let fetchContext = self.makeFetchContext(provider: provider, override: nil)
        let descriptor = spec.descriptor
        // Keep provider fetch work off MainActor so slow keychain/process reads don't stall menu/UI responsiveness.
        let outcome = await withTaskGroup(
            of: ProviderFetchOutcome.self,
            returning: ProviderFetchOutcome.self)
        { group in
            group.addTask {
                await descriptor.fetchOutcome(context: fetchContext)
            }
            return await group.next()!
        }
        guard self.isCurrentProviderRefreshGeneration(provider, generation: generation) else { return }
        let claudeAuthFingerprintAfterFetch = provider == .claude
            ? await Self.captureClaudeAuthFingerprintToken()
            : nil
        let claudeAuthChangedDuringFetch = Self.claudeAuthChangedDuringFetch(
            provider: provider,
            beforeFetch: claudeAuthStateBeforeFetch,
            afterFetchFingerprintToken: claudeAuthFingerprintAfterFetch)
        await Self.invalidateClaudeCredentialsFileCacheIfNeeded(changedDuringFetch: claudeAuthChangedDuringFetch)
        let claudeCredentialsChanged = Self.claudeCredentialsChanged(
            beforeFetch: claudeAuthStateBeforeFetch,
            changedDuringFetch: claudeAuthChangedDuringFetch)
        let shouldConsumeClaudeKeychainFingerprint = Self.shouldConsumeClaudeKeychainFingerprintChange(
            beforeFetch: claudeAuthStateBeforeFetch,
            changedDuringFetch: claudeAuthChangedDuringFetch)
        guard self.isCurrentProviderRefreshGeneration(provider, generation: generation) else { return }
        await self.applyProviderRefreshOutcome(
            provider: provider,
            outcome: outcome,
            context: ProviderRefreshOutcomeContext(
                generation: generation,
                codexExpectedGuard: codexExpectedGuard,
                tokenAccount: tokenAccount,
                priorTokenAccountSnapshot: priorTokenAccountSnapshot,
                claudeCredentialsChanged: claudeCredentialsChanged,
                shouldConsumeClaudeKeychainFingerprint: shouldConsumeClaudeKeychainFingerprint))
    }

    private func applyProviderRefreshOutcome(
        provider: UsageProvider,
        outcome: ProviderFetchOutcome,
        context: ProviderRefreshOutcomeContext) async
    {
        await MainActor.run {
            self.lastFetchAttempts[provider] = outcome.attempts
        }

        switch outcome.result {
        case let .success(result):
            let scoped = result.usage.scoped(to: provider)
            if provider == .codex,
               let codexExpectedGuard = context.codexExpectedGuard,
               !self.shouldApplyCodexUsageResult(expectedGuard: codexExpectedGuard, usage: scoped)
            {
                return
            }
            let backfilled = await MainActor.run { () -> UsageSnapshot? in
                guard self.isCurrentProviderRefreshGeneration(provider, generation: context.generation) else {
                    return nil
                }
                if context.claudeCredentialsChanged {
                    self.clearClaudeCredentialDerivedStateForCredentialSwapNow()
                }
                let resetBackfillSource = provider == .codex
                    ? self.codexLastKnownResetSnapshot(matching: context.codexExpectedGuard)
                    : self.lastKnownResetSnapshots[provider]
                let backfilled = scoped.backfillingResetTimes(from: resetBackfillSource)
                if provider == .codex {
                    let owner = context.codexExpectedGuard.flatMap { CodexHistoryOwnership.canonicalKey(for: $0.identity) }
                    self.handleCodexQuotaReminders(snapshot: backfilled, owner: owner)
                }
                self.handleQuotaWarningTransitions(provider: provider, snapshot: backfilled)
                self.handleRateLimitSound(provider: provider, snapshot: backfilled)
                self.handleSessionQuotaTransition(provider: provider, snapshot: backfilled)
                self.lastKnownResetSnapshots[provider] = backfilled
                self.snapshots[provider] = backfilled
                self.recordProviderRefreshSuccess(provider, measuredAt: backfilled.updatedAt)
                if let tokenSnapshot = self.tokenSnapshot(fromProviderSnapshot: backfilled, provider: provider) {
                    self.tokenSnapshots[provider] = tokenSnapshot
                    self.tokenErrors[provider] = nil
                    self.tokenFailureGates[provider]?.recordSuccess()
                } else if Self.tokenCostRequiresProviderSnapshot(provider) {
                    self.tokenSnapshots.removeValue(forKey: provider)
                    self.tokenErrors[provider] = nil
                }
                if provider == .claude, let account = context.tokenAccount {
                    self.cacheTokenAccountSnapshot(
                        provider: provider,
                        account: account,
                        snapshot: backfilled,
                        sourceLabel: result.sourceLabel)
                }
                self.lastSourceLabels[provider] = result.sourceLabel
                self.errors[provider] = nil
                self.failureGates[provider]?.recordSuccess()
                if provider == .codex {
                    self.rememberLiveSystemCodexEmailIfNeeded(scoped.accountEmail(for: .codex))
                    self.seedCodexAccountScopedRefreshGuard(accountEmail: scoped.accountEmail(for: .codex))
                }
                return backfilled
            }
            guard let backfilled else { return }
            if context.shouldConsumeClaudeKeychainFingerprint {
                _ = await Self.consumeClaudeKeychainFingerprintChangeWithoutPrompt()
            }
            await self.recordPlanUtilizationHistorySample(
                provider: provider,
                snapshot: backfilled)
            guard self.isCurrentProviderRefreshGeneration(provider, generation: context.generation) else { return }
            if let runtime = self.providerRuntimes[provider] {
                let context = ProviderRuntimeContext(
                    provider: provider, settings: self.settings, store: self)
                runtime.providerDidRefresh(context: context, provider: provider)
            }
            if provider == .codex {
                self.recordCodexHistoricalSampleIfNeeded(snapshot: backfilled)
            }
        case let .failure(error):
            if provider == .codex,
               let codexExpectedGuard = context.codexExpectedGuard,
               !self.shouldApplyCodexScopedFailure(expectedGuard: codexExpectedGuard)
            {
                return
            }
            guard self.isCurrentProviderRefreshGeneration(provider, generation: context.generation) else { return }
            self.recordStartupConnectivityRetryableFailure(error)
            if context.claudeCredentialsChanged {
                await self.clearClaudeCredentialDerivedStateForCredentialSwap()
            }
            if context.shouldConsumeClaudeKeychainFingerprint {
                _ = await Self.consumeClaudeKeychainFingerprintChangeWithoutPrompt()
            }
            await self.handleProviderFetchFailure(
                provider: provider,
                error: error,
                context: context)
        }
    }

    private func clearDisabledProviderRefreshState(_ provider: UsageProvider) async {
        self.refreshingProviders.remove(provider)
        await MainActor.run {
            self.snapshots.removeValue(forKey: provider)
            self.lastKnownResetSnapshots.removeValue(forKey: provider)
            self.errors[provider] = nil
            self.lastSourceLabels.removeValue(forKey: provider)
            self.lastFetchAttempts.removeValue(forKey: provider)
            self.accountSnapshots.removeValue(forKey: provider)
            if provider == .claude {
                self.claudeSwapCacheGeneration &+= 1
                self.claudeSwapAccounts = nil
                self.usagePoolClaudeAccounts = []
            }
            if provider == .codex {
                self.codexAccountSnapshots = []
            }
            if provider == .kilo {
                self.kiloScopeSnapshots = []
            }
            self.tokenSnapshots.removeValue(forKey: provider)
            self.tokenErrors[provider] = nil
            self.failureGates[provider]?.reset()
            self.tokenFailureGates[provider]?.reset()
            self.statuses.removeValue(forKey: provider)
            self.lastKnownSessionRemaining.removeValue(forKey: provider)
            self.lastKnownSessionWindowSource.removeValue(forKey: provider)
            self.quotaWarningState = self.quotaWarningState.filter { $0.key.provider != provider }
            self.lastTokenFetchAt.removeValue(forKey: provider)
        }
    }

    private struct ClaudeRefreshAuthState {
        let fingerprintToken: String
        let credentialsFileChanged: Bool
        let keychainFingerprintChanged: Bool
    }

    private nonisolated static func claudeCredentialsChanged(
        beforeFetch: ClaudeRefreshAuthState?,
        changedDuringFetch: Bool) -> Bool
    {
        beforeFetch?.credentialsFileChanged == true ||
            beforeFetch?.keychainFingerprintChanged == true ||
            changedDuringFetch
    }

    private nonisolated static func shouldConsumeClaudeKeychainFingerprintChange(
        beforeFetch: ClaudeRefreshAuthState?,
        changedDuringFetch: Bool) -> Bool
    {
        beforeFetch?.keychainFingerprintChanged == true || changedDuringFetch
    }

    private nonisolated static func claudeAuthChangedDuringFetch(
        provider: UsageProvider,
        beforeFetch: ClaudeRefreshAuthState?,
        afterFetchFingerprintToken: String?) -> Bool
    {
        provider == .claude && afterFetchFingerprintToken != beforeFetch?.fingerprintToken
    }

    private nonisolated static func captureClaudeRefreshAuthState(
        invalidateCredentialsFile: Bool) async -> ClaudeRefreshAuthState
    {
        await withTaskGroup(of: ClaudeRefreshAuthState.self, returning: ClaudeRefreshAuthState.self) { group in
            group.addTask {
                let fingerprintToken = ClaudeOAuthCredentialsStore.authFingerprintToken()
                let credentialsFileChanged = invalidateCredentialsFile
                    ? ClaudeOAuthCredentialsStore.invalidateCacheIfCredentialsFileChanged()
                    : false
                let keychainFingerprintChanged = ClaudeOAuthCredentialsStore
                    .claudeKeychainFingerprintChangedWithoutConsuming()
                return ClaudeRefreshAuthState(
                    fingerprintToken: fingerprintToken,
                    credentialsFileChanged: credentialsFileChanged,
                    keychainFingerprintChanged: keychainFingerprintChanged)
            }
            return await group.next()!
        }
    }

    private nonisolated static func captureClaudeAuthFingerprintToken() async -> String {
        await withTaskGroup(of: String.self, returning: String.self) { group in
            group.addTask {
                ClaudeOAuthCredentialsStore.authFingerprintToken()
            }
            return await group.next()!
        }
    }

    private nonisolated static func invalidateClaudeCredentialsFileCacheIfChanged() async -> Bool {
        await withTaskGroup(of: Bool.self, returning: Bool.self) { group in
            group.addTask {
                ClaudeOAuthCredentialsStore.invalidateCacheIfCredentialsFileChanged()
            }
            return await group.next()!
        }
    }

    private nonisolated static func invalidateClaudeCredentialsFileCacheIfNeeded(changedDuringFetch: Bool) async {
        guard changedDuringFetch else { return }
        _ = await self.invalidateClaudeCredentialsFileCacheIfChanged()
    }

    private nonisolated static func consumeClaudeKeychainFingerprintChangeWithoutPrompt() async -> Bool {
        await withTaskGroup(of: Bool.self, returning: Bool.self) { group in
            group.addTask {
                ClaudeOAuthCredentialsStore.consumeClaudeKeychainFingerprintChangeWithoutPrompt()
            }
            return await group.next()!
        }
    }

    private func clearClaudeCredentialDerivedStateForCredentialSwap() async {
        await MainActor.run {
            self.clearClaudeCredentialDerivedStateForCredentialSwapNow()
        }
    }

    private func clearClaudeCredentialDerivedStateForCredentialSwapNow() {
        self.snapshots.removeValue(forKey: .claude)
        self.lastKnownResetSnapshots.removeValue(forKey: .claude)
        self.errors[.claude] = nil
        self.lastSourceLabels.removeValue(forKey: .claude)
        self.accountSnapshots.removeValue(forKey: .claude)
        self.tokenSnapshots.removeValue(forKey: .claude)
        self.tokenErrors[.claude] = nil
        self.failureGates[.claude]?.reset()
        self.tokenFailureGates[.claude]?.reset()
        self.lastKnownSessionRemaining.removeValue(forKey: .claude)
        self.lastKnownSessionWindowSource.removeValue(forKey: .claude)
        self.quotaWarningState = self.quotaWarningState.filter { $0.key.provider != .claude }
        self.lastTokenFetchAt.removeValue(forKey: .claude)
    }

    private func handleProviderFetchFailure(
        provider: UsageProvider,
        error: Error,
        context: ProviderRefreshOutcomeContext) async
    {
        let shouldNotifyPermissionPrompt = Self.isPermissionPromptWaiting(error)
        await MainActor.run {
            guard self.isCurrentProviderRefreshGeneration(provider, generation: context.generation) else { return }
            defer { self.recordManualProviderFailure(provider) }
            if provider == .claude,
               ClaudeUsageError.isClaudeOAuthUsageRateLimit(error)
            {
                if let (account, cached) = self.validatedClaudeOAuthTokenAccountFallback(context: context),
                   let snapshot = cached.snapshot
                {
                    self.snapshots[provider] = snapshot
                    self.lastKnownResetSnapshots[provider] = snapshot
                    self.lastSourceLabels[provider] = "oauth"
                    self.cacheTokenAccountSnapshot(
                        provider: provider,
                        account: account,
                        snapshot: snapshot,
                        sourceLabel: "oauth")
                    self.errors[provider] = nil
                    self.failureGates[provider]?.reset()
                    return
                }
                // Credential-change cleanup runs before failure handling and removes all unscoped Claude state.
                // A surviving OAuth snapshot therefore belongs to the credential observed across this refresh.
                if context.tokenAccount == nil,
                   self.snapshots[provider] != nil,
                   self.lastSourceLabels[provider] == "oauth"
                {
                    self.errors[provider] = nil
                    self.failureGates[provider]?.reset()
                    return
                }
            }
            let hadPriorData = self.snapshots[provider] != nil
            let preservesPriorData = Self.shouldPreservePriorSnapshot(
                after: error,
                hadPriorData: hadPriorData) ||
                (provider == .claude && hadPriorData && ClaudeUsageFetcher.isCLIRateLimitError(error)) ||
                (hadPriorData && Self.isManualCodexRateLimit(error))
            let shouldSurface =
                self.failureGates[provider]?
                    .shouldSurfaceError(onFailureWithPriorData: hadPriorData) ?? true
            let preservesClaudeWebSessionFailure =
                provider == .claude &&
                hadPriorData &&
                Self.isClaudeWebSessionRefreshFailure(error)
            if preservesClaudeWebSessionFailure,
               !shouldSurface
            {
                self.errors[provider] = nil
                return
            }
            if provider == .claude,
               preservesPriorData,
               Self.isClaudeUsageProbeTimeout(error) || ClaudeUsageFetcher.isCLIRateLimitError(error)
            {
                self.errors[provider] = nil
                return
            }
            if preservesPriorData, !shouldSurface {
                self.errors[provider] = nil
                return
            }
            if shouldSurface {
                self.errors[provider] = error.localizedDescription
                if !preservesPriorData, !preservesClaudeWebSessionFailure {
                    self.snapshots.removeValue(forKey: provider)
                }
            } else {
                self.errors[provider] = nil
            }
            if shouldNotifyPermissionPrompt {
                self.postPermissionPromptNotificationIfNeeded(provider: provider, error: error)
            }
        }
        guard self.isCurrentProviderRefreshGeneration(provider, generation: context.generation) else { return }
        if let runtime = self.providerRuntimes[provider] {
            let context = ProviderRuntimeContext(
                provider: provider, settings: self.settings, store: self)
            runtime.providerDidFail(context: context, provider: provider, error: error)
        }
    }

    func recordProviderRefreshSuccess(_ provider: UsageProvider, measuredAt: Date) {
        self.manualProviderReadings[provider] = ManualUsageRefreshContext.active
            ? UsageRefreshReading(measuredAt: measuredAt, isCached: false) : nil
    }

    func recordManualProviderFailure(_ provider: UsageProvider) {
        guard ManualUsageRefreshContext.active, !Task.isCancelled else { return }
        self.manualProviderReadings[provider] = UsageRefreshReading(
            measuredAt: self.snapshot(for: provider)?.updatedAt, isCached: true)
    }

    static func isManualCodexRateLimit(_ error: Error) -> Bool {
        guard ManualUsageRefreshContext.active,
              case .serverError(429, _) = error as? CodexOAuthFetchError
        else { return false }
        return true
    }

    private func validatedClaudeOAuthTokenAccountFallback(
        context: ProviderRefreshOutcomeContext) -> (ProviderTokenAccount, TokenAccountUsageSnapshot)?
    {
        guard let fetchedAccount = context.tokenAccount,
              let cached = context.priorTokenAccountSnapshot,
              cached.account.id == fetchedAccount.id,
              cached.sourceLabel == "oauth",
              cached.snapshot != nil,
              let currentAccount = self.uniqueTokenAccount(provider: .claude, accountID: fetchedAccount.id),
              cached.cacheKey == self.tokenAccountSnapshotCacheKey(provider: .claude, account: currentAccount)
        else {
            return nil
        }
        return (currentAccount, cached)
    }

    private func tokenAccountSnapshot(
        provider: UsageProvider,
        account: ProviderTokenAccount?) -> TokenAccountUsageSnapshot?
    {
        guard let account else { return nil }
        return self.accountSnapshots[provider]?.first { cached in
            cached.account.id == account.id &&
                cached.cacheKey == self.tokenAccountSnapshotCacheKey(provider: provider, account: account)
        }
    }

    private static func shouldPreservePriorSnapshot(after error: Error, hadPriorData: Bool) -> Bool {
        guard hadPriorData else { return false }
        if error is CancellationError { return true }
        if self.isPreservableNetworkTransportError(error) { return true }

        let message = error.localizedDescription.lowercased()
        return message.contains("timed out") ||
            message.contains("timeout") ||
            message.contains("cancelled") ||
            message.contains("network connection was lost") ||
            message.contains("not connected to the internet")
    }

    static func isPreservableNetworkTransportError(_ error: Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return false }
        switch nsError.code {
        case NSURLErrorTimedOut,
             NSURLErrorCancelled,
             NSURLErrorNetworkConnectionLost,
             NSURLErrorNotConnectedToInternet,
             NSURLErrorCannotFindHost,
             NSURLErrorCannotConnectToHost,
             NSURLErrorDNSLookupFailed:
            return true
        default:
            return false
        }
    }

    static func startupConnectivityRetryDelay(forAttempt attempt: Int) -> TimeInterval? {
        let delays: [TimeInterval] = [15, 45, 120, 300]
        guard attempt >= 1, attempt <= delays.count else { return nil }
        return delays[attempt - 1]
    }

    static func isStartupConnectivityRetryableError(_ error: Error) -> Bool {
        if error is CancellationError { return false }

        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorTimedOut,
                 NSURLErrorNetworkConnectionLost,
                 NSURLErrorNotConnectedToInternet,
                 NSURLErrorCannotFindHost,
                 NSURLErrorCannotConnectToHost,
                 NSURLErrorDNSLookupFailed:
                return true
            default:
                return false
            }
        }

        let message = error.localizedDescription.lowercased()
        return message.contains("timed out") ||
            message.contains("timeout") ||
            message.contains("network connection was lost") ||
            message.contains("not connected to the internet") ||
            message.contains("cannot find host") ||
            message.contains("cannot connect to host") ||
            message.contains("dns lookup")
    }

    private static func isClaudeUsageProbeTimeout(_ error: Error) -> Bool {
        if case ClaudeStatusProbeError.timedOut = error { return true }
        return error.localizedDescription == ClaudeStatusProbeError.timedOut.localizedDescription
    }

    private static func isClaudeWebSessionRefreshFailure(_ error: Error) -> Bool {
        if case ClaudeWebAPIFetcher.FetchError.unauthorized = error { return true }
        return error.localizedDescription == ClaudeWebAPIFetcher.FetchError.unauthorized.localizedDescription
    }

    nonisolated static func isPermissionPromptWaiting(_ error: Error) -> Bool {
        let message = error.localizedDescription.lowercased()
        return (message.contains("prompt") && message.contains("waiting")) ||
            message.contains("permission prompt") ||
            message.contains("folder trust prompt")
    }

    private func postPermissionPromptNotificationIfNeeded(provider: UsageProvider, error: Error) {
        let now = Date()
        if let last = self.lastPermissionPromptNotificationAt[provider],
           now.timeIntervalSince(last) < 10 * 60
        {
            return
        }
        self.lastPermissionPromptNotificationAt[provider] = now
        let providerName = ProviderDescriptorRegistry.descriptor(for: provider).metadata.displayName
        AppNotifications.shared.post(
            idPrefix: "permission-prompt-\(provider.rawValue)",
            title: L("%@ is waiting for permission", providerName),
            body: error.localizedDescription,
            soundEnabled: false)
    }
}
