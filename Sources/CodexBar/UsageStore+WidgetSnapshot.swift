import CodexBarCore
import Foundation
#if canImport(WidgetKit)
import WidgetKit
#endif

extension UsageStore {
    func persistWidgetSnapshot(reason: String) {
        let snapshot = self.makeWidgetSnapshot()
        let generatedAt = snapshot.generatedAt
        let nextRefreshAt = self.agentMeterNextRefreshAt(generatedAt: generatedAt)
        let snapshotSequence = AgentMeterSnapshotSequenceStore.next()
        let rawAgentMeterSnapshot = self.claudeSwapSnapshot(AgentMeterSnapshot(
            widgetSnapshot: snapshot,
            snapshotSequence: snapshotSequence,
            producer: AgentMeterSnapshotProducer.current(),
            nextRefreshAt: nextRefreshAt), nextRefreshAt: nextRefreshAt)
        let previousAgentMeterSnapshot = snapshot.entries.isEmpty && !snapshot.enabledProviders.isEmpty
            ? self.loadPreviousAgentMeterSnapshotForTransientEmptyRepair()
            : nil
        let agentMeterSnapshot = rawAgentMeterSnapshot.preservingPreviousProvidersOnTransientEmpty(
            previous: previousAgentMeterSnapshot,
            nextRefreshAt: nextRefreshAt,
            now: generatedAt)
        let dailyUsageByProvider = Dictionary(
            uniqueKeysWithValues: snapshot.entries.map { ($0.provider.rawValue, $0.dailyUsage) })
        var accountLabels: [String: String] = [:]
        for (index, account) in self.usagePoolClaudeAccounts.enumerated() {
            accountLabels[account.id] = UsagePoolPresentation.displayName(
                account.displayName, index: index, hideNames: self.settings.hidePersonalInfo)
        }
        if let codex = self.snapshots[.codex] {
            accountLabels["codex"] = UsagePoolPresentation.displayName(
                CodexPlanFormatting.displayName(codex.loginMethod(for: .codex)) ?? "Login",
                index: 0, hideNames: self.settings.hidePersonalInfo)
        }
        let agentMeterPhoneSnapshot = AgentMeterPhoneSnapshot(
            agentMeterSnapshot: agentMeterSnapshot,
            dailyUsageByProvider: dailyUsageByProvider,
            accountLabels: accountLabels)
        let activeClaudeID = self.usagePoolClaudeAccounts.first(where: UsagePoolViewModel.isInUse)?.id
        let previousTask = self.widgetSnapshotPersistTask
        self.widgetSnapshotPersistTask = Task { @MainActor in
            _ = await previousTask?.result

            if let override = self._test_widgetSnapshotSaveOverride {
                await override(snapshot)
                if let agentMeterOverride = self._test_agentMeterSnapshotSaveOverride {
                    await agentMeterOverride(agentMeterSnapshot)
                }
                if let phoneOverride = self._test_agentMeterPhoneSnapshotSaveOverride {
                    await phoneOverride(agentMeterPhoneSnapshot)
                }
                return
            }

            await Task.detached(priority: .utility) {
                WidgetSnapshotStore.save(snapshot)
                try? AgentMeterSnapshotStore.save(agentMeterSnapshot)
                var phoneSnapshot = agentMeterPhoneSnapshot
                phoneSnapshot.updateLiveDetails(
                    count: LiveAgentCount.read(), mode: .load(), now: Date(), activeClaudeID: activeClaudeID)
                try? AgentMeterPhoneSnapshotStore.save(phoneSnapshot)
            }.value
            #if canImport(WidgetKit)
            WidgetCenter.shared.reloadAllTimelines()
            #endif
        }
    }

    private func agentMeterNextRefreshAt(generatedAt: Date) -> Date? {
        self.settings.refreshFrequency.seconds.map { generatedAt.addingTimeInterval($0) }
    }

    private func loadPreviousAgentMeterSnapshotForTransientEmptyRepair() -> AgentMeterSnapshot? {
        if let override = self._test_agentMeterSnapshotLoadOverride {
            return override()
        }
        return AgentMeterSnapshotStore.load()
    }

    private func makeWidgetSnapshot() -> WidgetSnapshot {
        let enabledProviders = self.enabledProviders()
        let entries = UsageProvider.allCases.compactMap { provider in
            self.makeWidgetEntry(for: provider)
        }
        return WidgetSnapshot(entries: entries, enabledProviders: enabledProviders, generatedAt: Date())
    }

    private func makeWidgetEntry(for provider: UsageProvider) -> WidgetSnapshot.ProviderEntry? {
        guard let snapshot = self.snapshots[provider] else { return nil }

        let tokenSnapshot = self.tokenSnapshot(fromProviderSnapshot: snapshot, provider: provider) ?? self
            .tokenSnapshots[provider]
        let dailyUsage = tokenSnapshot?.daily.map { entry in
            WidgetSnapshot.DailyUsagePoint(
                dayKey: entry.date,
                totalTokens: entry.totalTokens,
                costUSD: entry.costUSD)
        } ?? []

        let tokenUsage = Self.widgetTokenUsageSummary(from: tokenSnapshot, provider: provider)
        let usageRows = self.widgetUsageRows(provider: provider, snapshot: snapshot)

        let creditsUsed: Double?
        let creditsRemaining: Double?
        let codeReviewRemaining: Double?
        if provider == .codex {
            let projection = self.codexConsumerProjection(
                surface: .widget,
                snapshotOverride: snapshot,
                now: snapshot.updatedAt)
            let displayOnlyExtrasHidden = projection.dashboardVisibility == .displayOnly
            let events = displayOnlyExtrasHidden ? nil : projection.credits?.snapshot?.events
            creditsUsed = events.flatMap { $0.isEmpty ? nil : $0.reduce(0) { $0 + $1.creditsUsed } }
            creditsRemaining = displayOnlyExtrasHidden ? nil : projection.credits?.remaining
            codeReviewRemaining = displayOnlyExtrasHidden ? nil : projection.remainingPercent(for: .codeReview)
        } else {
            creditsUsed = nil
            creditsRemaining = nil
            codeReviewRemaining = nil
        }

        return WidgetSnapshot.ProviderEntry(
            provider: provider,
            updatedAt: snapshot.updatedAt,
            primary: snapshot.primary,
            secondary: snapshot.secondary,
            tertiary: snapshot.tertiary,
            usageRows: usageRows,
            providerCost: snapshot.providerCost,
            creditsUsed: creditsUsed,
            creditsRemaining: creditsRemaining,
            codeReviewRemainingPercent: codeReviewRemaining,
            tokenUsage: tokenUsage,
            dailyUsage: dailyUsage)
    }

    private nonisolated static func widgetTokenUsageSummary(
        from snapshot: CostUsageTokenSnapshot?,
        provider: UsageProvider) -> WidgetSnapshot.TokenUsageSummary?
    {
        guard let snapshot else { return nil }
        let fallbackTokens = snapshot.daily.compactMap(\.totalTokens).reduce(0, +)
        let monthTokensValue = snapshot.last30DaysTokens ?? (fallbackTokens > 0 ? fallbackTokens : nil)
        let sessionLabel = provider == .bedrock || provider == .mistral ? "Latest billing day" : "Today"
        let monthLabel = snapshot.historyLabel ?? (snapshot.historyDays == 1 ? "Today" : "\(snapshot.historyDays)d")
        return WidgetSnapshot.TokenUsageSummary(
            sessionCostUSD: snapshot.sessionCostUSD,
            sessionTokens: snapshot.sessionTokens,
            last30DaysCostUSD: snapshot.last30DaysCostUSD,
            last30DaysTokens: monthTokensValue,
            currencyCode: snapshot.currencyCode,
            sessionLabel: sessionLabel,
            last30DaysLabel: monthLabel)
    }

    private func widgetUsageRows(
        provider: UsageProvider,
        snapshot: UsageSnapshot) -> [WidgetSnapshot.WidgetUsageRowSnapshot]
    {
        let metadata = ProviderDefaults.metadata[provider]
        if provider == .codex {
            let projection = self.codexConsumerProjection(
                surface: .widget,
                snapshotOverride: snapshot,
                now: snapshot.updatedAt)
            return projection.visibleRateLanes.compactMap { lane in
                guard let window = projection.rateWindow(for: lane) else { return nil }
                let title = switch lane {
                case .session:
                    metadata?.sessionLabel ?? "Session"
                case .weekly:
                    metadata?.weeklyLabel ?? "Weekly"
                }
                return WidgetSnapshot.WidgetUsageRowSnapshot(
                    id: lane.rawValue,
                    title: title,
                    percentLeft: window.remainingPercent)
            }
        }
        if provider == .antigravity,
           let rows = Self.antigravityQuotaSummaryWidgetRows(snapshot: snapshot),
           !rows.isEmpty
        {
            return rows
        }
        if provider == .antigravity,
           snapshot.primary == nil,
           snapshot.secondary == nil,
           let rows = Self.antigravityLegacyExtraWidgetRows(snapshot: snapshot),
           !rows.isEmpty
        {
            return rows
        }

        let primaryTitle: String = {
            if provider == .grok,
               let dyn = GrokProviderDescriptor.primaryLabel(window: snapshot.primary)
            {
                return dyn
            }
            return metadata?.sessionLabel ?? "Session"
        }()

        var rows: [WidgetSnapshot.WidgetUsageRowSnapshot] = [
            WidgetSnapshot.WidgetUsageRowSnapshot(
                id: "primary",
                title: primaryTitle,
                percentLeft: snapshot.primary?.remainingPercent),
            WidgetSnapshot.WidgetUsageRowSnapshot(
                id: "secondary",
                title: metadata?.weeklyLabel ?? "Weekly",
                percentLeft: snapshot.secondary?.remainingPercent),
        ]
        if metadata?.supportsOpus == true {
            rows.append(WidgetSnapshot.WidgetUsageRowSnapshot(
                id: "tertiary",
                title: metadata?.opusLabel ?? "Opus",
                percentLeft: snapshot.tertiary?.remainingPercent))
        }
        var seenIDs = Set(rows.map(\.id))
        for extra in snapshot.extraRateWindows ?? [] where extra.usageKnown && seenIDs.insert(extra.id).inserted {
            rows.append(WidgetSnapshot.WidgetUsageRowSnapshot(
                id: extra.id,
                title: extra.title,
                percentLeft: extra.window.remainingPercent))
        }
        return rows.filter { $0.percentLeft != nil }
    }

    private nonisolated static let antigravityQuotaSummaryWindowIDPrefix = "antigravity-quota-summary-"
    private nonisolated static let antigravityCompactFallbackWindowIDPrefix = "antigravity-compact-fallback-"

    private nonisolated static func antigravityQuotaSummaryWidgetRows(
        snapshot: UsageSnapshot) -> [WidgetSnapshot.WidgetUsageRowSnapshot]?
    {
        guard let windows = snapshot.extraRateWindows?.filter({
            $0.id.hasPrefix(Self.antigravityQuotaSummaryWindowIDPrefix)
        }), !windows.isEmpty else {
            return nil
        }
        return windows.map { namedWindow in
            WidgetSnapshot.WidgetUsageRowSnapshot(
                id: namedWindow.id,
                title: namedWindow.title,
                percentLeft: namedWindow.usageKnown ? namedWindow.window.remainingPercent : nil)
        }
    }

    private nonisolated static func antigravityLegacyExtraWidgetRows(
        snapshot: UsageSnapshot) -> [WidgetSnapshot.WidgetUsageRowSnapshot]?
    {
        let windows = snapshot.extraRateWindows?
            .filter { $0.id.hasPrefix(Self.antigravityCompactFallbackWindowIDPrefix) && $0.usageKnown }
        guard let windows, !windows.isEmpty else { return nil }
        return windows.map { namedWindow in
            WidgetSnapshot.WidgetUsageRowSnapshot(
                id: namedWindow.id,
                title: namedWindow.title,
                percentLeft: namedWindow.window.remainingPercent)
        }
    }
}
