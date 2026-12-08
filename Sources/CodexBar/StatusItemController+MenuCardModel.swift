import CodexBarCore
import Foundation

extension StatusItemController {
    func menuCardModel(
        for provider: UsageProvider?,
        snapshotOverride: UsageSnapshot? = nil,
        errorOverride: String? = nil,
        forceOverrideCard: Bool = false,
        accountOverride: AccountInfo? = nil,
        claudeSwapAccount: AgentMeterProviderSnapshot? = nil) -> UsageMenuCardView.Model?
    {
        let target = provider ?? self.store.enabledProvidersForDisplay().first ?? .codex
        let metadata = self.store.metadata(for: target)

        let usesOverrideCard = forceOverrideCard || snapshotOverride != nil || errorOverride != nil
        let surface: CodexConsumerProjection.Surface = if usesOverrideCard {
            .overrideCard
        } else {
            .liveCard
        }
        // Override cards belong to a specific account/context. Never fall back to
        // provider-level live data here; that can belong to a different account.
        let snapshot: UsageSnapshot? = if surface == .overrideCard {
            snapshotOverride
        } else {
            snapshotOverride ?? self.store.snapshot(for: target)
        }
        let projectedTokenSnapshot = self.store.tokenSnapshot(fromProviderSnapshot: snapshot, provider: target)
        let storedTokenSnapshot = UsageStore.tokenCostRequiresProviderSnapshot(target)
            ? nil
            : self.store.tokenSnapshot(for: target)
        let now = Date()
        let codexProjection = self.store.codexConsumerProjectionIfNeeded(
            for: target,
            surface: surface,
            snapshotOverride: snapshotOverride,
            errorOverride: errorOverride,
            now: now)
        let credits: CreditsSnapshot?
        let creditsError: String?
        let dashboard: OpenAIDashboardSnapshot?
        let dashboardError: String?
        let tokenSnapshot: CostUsageTokenSnapshot?
        let tokenError: String?
        if let codexProjection {
            credits = codexProjection.credits?.snapshot
            creditsError = codexProjection.credits?.userFacingError
            dashboard = nil
            dashboardError = codexProjection.userFacingErrors.dashboard
            if surface == .liveCard {
                tokenSnapshot = projectedTokenSnapshot ?? storedTokenSnapshot
                tokenError = self.store.tokenError(for: target)
            } else {
                tokenSnapshot = projectedTokenSnapshot
                tokenError = nil
            }
        } else if ProviderDescriptorRegistry.descriptor(for: target).tokenCost.supportsTokenCost,
                  surface == .liveCard
        {
            credits = nil
            creditsError = nil
            dashboard = nil
            dashboardError = nil
            tokenSnapshot = projectedTokenSnapshot ?? storedTokenSnapshot
            tokenError = self.store.tokenError(for: target)
        } else {
            credits = nil
            creditsError = nil
            dashboard = nil
            dashboardError = nil
            tokenSnapshot = projectedTokenSnapshot
            tokenError = nil
        }

        let sourceLabel = snapshotOverride == nil ? self.store.sourceLabel(for: target) : nil
        let kiloAutoMode = target == .kilo && self.settings.kiloUsageDataSource == .auto
        // Abacus uses primary for monthly credits (no secondary window)
        let paceWindow = target == .abacus ? snapshot?.primary : snapshot?.secondary
        let weeklyPace: UsagePace? = if claudeSwapAccount != nil {
            nil
        } else if let codexProjection,
                  let weekly = codexProjection.rateWindow(for: .weekly)
        {
            self.store.weeklyPace(provider: target, window: weekly, now: now)
        } else {
            paceWindow.flatMap { window in
                self.store.weeklyPace(provider: target, window: window, now: now)
            }
        }
        let fallbackAccount = accountOverride
            ?? (metadata.usesAccountFallback
                ? self.store.accountInfo(for: target)
                : AccountInfo(email: nil, plan: nil))
        let input = UsageMenuCardView.Model.Input(
            provider: target,
            metadata: metadata,
            snapshot: snapshot,
            codexProjection: codexProjection,
            credits: credits,
            creditsError: creditsError,
            dashboard: dashboard,
            dashboardError: dashboardError,
            tokenSnapshot: tokenSnapshot,
            tokenError: tokenError,
            account: fallbackAccount,
            isRefreshing: self.store.shouldShowRefreshingMenuCardIndicator(for: target),
            lastError: errorOverride
                ?? codexProjection?.userFacingErrors.usage
                ?? self.store.userFacingError(for: target),
            refreshReading: claudeSwapAccount.flatMap { self.store.claudeManualRefreshReadings[$0.id] }
                ?? (usesOverrideCard ? snapshotOverride.flatMap { snapshot in
                    errorOverride.map { _ in UsageRefreshReading(measuredAt: snapshot.updatedAt, isCached: true) }
                } : self.store.manualProviderReadings[target]),
            quotaRefreshFailed: claudeSwapAccount.map { $0.status != .ok }
                ?? (usesOverrideCard ? errorOverride != nil : self.store.errors[target] != nil),
            dashboardRefreshFailed: !usesOverrideCard && self.store.lastOpenAIDashboardError != nil,
            usageBarsShowUsed: self.settings.usageBarsShowUsed,
            resetTimeDisplayStyle: self.settings.resetTimeDisplayStyle,
            tokenCostUsageEnabled: self.settings.isCostUsageEffectivelyEnabled(for: target),
            showOptionalCreditsAndExtraUsage: target == .claude || target == .codex ||
                self.settings.showOptionalCreditsAndExtraUsage,
            copilotBudgetExtrasEnabled: self.settings.copilotBudgetExtrasEnabled,
            sourceLabel: sourceLabel,
            kiloAutoMode: kiloAutoMode,
            hidePersonalInfo: self.settings.hidePersonalInfo,
            weeklyPace: weeklyPace,
            claudeSwapAccount: claudeSwapAccount,
            quotaWarningThresholds: [
                .session: self.quotaWarningMarkerThresholds(provider: target, window: .session),
                .weekly: self.quotaWarningMarkerThresholds(provider: target, window: .weekly),
            ],
            workDaysPerWeek: self.settings.weeklyProgressWorkDays,
            usesLiveSubtitle: surface == .liveCard,
            now: now)
        var model = UsageMenuCardView.Model.make(input)
        if let events = codexProjection?.credits?.snapshot?.events, !events.isEmpty {
            let used = events.reduce(0) { $0 + $1.creditsUsed }
            model.creditsText = [model.creditsText, "Credits used (reported history): \(used.formatted())"]
                .compactMap(\.self).joined(separator: " · ")
        }
        return model
    }

    func accountInfo(for account: CodexVisibleAccount) -> AccountInfo {
        AccountInfo(email: account.email, plan: account.workspaceLabel)
    }

    private func quotaWarningMarkerThresholds(provider: UsageProvider, window: QuotaWarningWindow) -> [Int] {
        guard self.settings.quotaWarningMarkersVisible else { return [] }
        guard self.settings.quotaWarningEnabled(provider: provider, window: window) else { return [] }
        return self.settings.resolvedQuotaWarningThresholds(provider: provider, window: window)
    }
}

extension StatusItemController {
    func claudeSwapMenuCardModels() -> [UsageMenuCardView.Model] {
        (self.store.claudeSwapAccounts ?? []).compactMap { account in
            guard var model = self.menuCardModel(
                for: .claude,
                snapshotOverride: account.claudeSwapUsageSnapshot,
                errorOverride: account.status == .ok ? nil : account.lastError ?? account.status.rawValue,
                forceOverrideCard: true,
                accountOverride: AccountInfo(email: nil, plan: nil),
                claudeSwapAccount: account) else { return nil }
            model.providerName = account.accountDisplayName
            // The header draws the Claude wordmark rather than providerName, so without this the
            // two account cards are identical on screen. The active marker has its own badge.
            model.seatName = account.accountDisplayHint ?? account.accountLabel
            model.seatIsLive = account.isActiveCLI == true
            return model
        }
    }
}
