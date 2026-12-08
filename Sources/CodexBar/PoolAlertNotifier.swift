import CodexBarCore
import Foundation
import UserNotifications

@MainActor
final class PoolAlertNotifier {
    static let receiptsKey = "poolAlertReceipts"
    private let defaults: UserDefaults
    private var receipts: PoolAlertPlanner.Receipts
    private var hasEvaluatedMode = false
    var postForTesting: ((PoolAlertPlanner.Post) -> Void)?

    init(defaults: UserDefaults) {
        self.defaults = defaults
        self.receipts = defaults.data(forKey: Self.receiptsKey).flatMap {
            try? JSONDecoder().decode(PoolAlertPlanner.Receipts.self, from: $0)
        } ?? .init()
    }

    func evaluate(
        presentation: UsagePoolPresentation, enabled: Bool, providers: [UsageProvider], codexReadFailed: Bool,
        isCurrent: @escaping (UsageProvider) -> Bool)
    {
        let mode = presentation.currentClaudeMode
        let logins = Dictionary(uniqueKeysWithValues: providers.map {
            ($0, presentation.alertLogins(for: $0, codexReadFailed: codexReadFailed))
        })
        let planner = PoolAlertPlanner(
            now: presentation.model.now, enabled: enabled, logins: logins,
            mode: mode,
            // Only a fresh install has no history to compare with; after that, receipts decide.
            firstModeEvaluation: !self.hasEvaluatedMode && self.receipts.lastSwitch == nil
                && self.receipts.lastFailure == nil)
        if mode != nil { self.hasEvaluatedMode = true }
        let plan = planner.evaluate(receipts: self.receipts)
        if self.receipts != plan.receipts {
            self.receipts = plan.receipts
            self.defaults.set(try? JSONEncoder().encode(self.receipts), forKey: Self.receiptsKey)
        }

        if let post = self.postForTesting {
            plan.posts.forEach(post)
            return
        }
        AppNotifications.shared.removeDelivered(identifiers: plan.removals)
        for post in plan.posts {
            let tracked = self.tracks(post.id)
            self.deliver(post, isCurrent: { [weak self] in
                isCurrent(post.provider) && (!tracked || self?.tracks(post.id) == true)
            })
        }
    }

    /// QA only: AGENTMETER_QA_ALLOW=1 AGENTMETER_QA_ALERTS=1 posts one sample of each alert at launch,
    /// to check delivery (icons, logos, banners, sounds, grouping and taps) on a real Mac.
    func postQASamples(environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard environment["AGENTMETER_QA_ALLOW"] == "1", environment["AGENTMETER_QA_ALERTS"] == "1" else { return }
        let samples: [PoolAlertPlanner.Post] = [
            .init(id: "qa-claude-switch", kind: "qa-claude-switch", provider: .claude, title: "Claude moved to Personal",
                  body: "work-5 about to run out (5h at 98%). Back on work at 13:30.", level: .active),
            .init(id: "qa-claude-return", kind: "qa-claude-return", provider: .claude, title: "Claude back on work-5",
                  body: "5h window reset. Personal used 3% while covering.", level: .passive),
            .init(id: "qa-codex-use-reset", kind: "qa-codex-use-reset", provider: .codex, title: "Codex out: use a banked reset?",
                  body: "Pro 20x and Pro 10x used up until Mon 15:00 (5d 6h). Pro 20x has 2 resets saved.",
                  level: .timeSensitive),
            .init(id: "qa-codex-expiry", kind: "qa-codex-expiry", provider: .codex, title: "Codex reset expires tomorrow",
                  body: "Pro 20x: 1 of 2 saved resets expires Sat 22:23. Weekly is 71% used, so using it now gains you 71%.",
                  level: .active),
            .init(id: "qa-claude-all-used", kind: "qa-claude-all-used", provider: .claude, title: "Claude: all logins used up",
                  body: "work-5 back 13:30. Personal back Wed 05:00. No banked resets.", level: .timeSensitive),
            .init(id: "qa-claude-failed", kind: "qa-claude-failed", provider: .claude, title: "Claude switch failed",
                  body: "work-5 is out but the move to Personal failed (keychain timed out). Switch by hand.",
                  level: .timeSensitive),
        ]
        for (index, post) in samples.enumerated() {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2 * index))
                self.deliver(post)
            }
        }
    }

    private func deliver(_ post: PoolAlertPlanner.Post, isCurrent: @escaping @MainActor () -> Bool = { true }) {
        let delivery: (UNNotificationInterruptionLevel, Double) = switch post.level {
        case .passive: (.passive, 0.2)
        case .active: (.active, 0.6)
        case .timeSensitive: (.timeSensitive, 1.0)
        }
        AppNotifications.shared.post(
            idPrefix: post.provider.rawValue, title: post.title, body: post.body,
            soundEnabled: post.level == .timeSensitive, identifier: post.id, interruptionLevel: delivery.0,
            threadIdentifier: post.provider.rawValue, relevanceScore: delivery.1,
            userInfo: ["provider": post.provider.rawValue], attachmentProvider: post.provider,
            pushKind: post.pushKind, pushBody: post.pushBody, pushEventID: post.isUrgent ? post.id : nil,
            isCurrent: isCurrent)
    }

    private func tracks(_ id: String) -> Bool {
        self.receipts.overflow?.id == id || self.receipts.failureID == id || self.receipts.signInID == id
            || self.receipts.outages.values.contains { $0.id == id || $0.advisoryID == id }
    }
}

extension UsagePoolPresentation {
    fileprivate func alertLogins(for provider: UsageProvider, codexReadFailed: Bool) -> [PoolAlertPlanner.Login] {
        let accounts = provider == .claude ? self.accounts : self.codexAccounts
        return accounts.enumerated().map { index, account in
            let name = self.name(account, index: index)
            let row = UsagePoolFleet.row(account, name: name, now: self.model.now)
            let resets: [PoolAlertPlanner.Reset]
            if provider == .claude {
                resets = (self.model.claudeResets(account)?.available(at: self.model.now) ?? []).map { grant in
                    .init(id: grant.label.isEmpty ? nil : grant.label, expiresAt: grant.expiresAt,
                          count: grant.resetsLeft, usableNow: grant.unavailableReason(at: self.model.now) == nil)
                }
            } else {
                resets = (self.codexModels[account.id]?.availableResets ?? []).map {
                    .init(id: $0.id, expiresAt: $0.expiresAt)
                }
            }
            let reading = provider == .codex && account.isActive && codexReadFailed ? .unreadable : row.readingStatus
            return .init(id: account.id, name: name, isPersonal: account.isPersonal, reading: reading,
                         session: row.session?.awaitingRead == true ? nil : account.session,
                         weekly: row.weekly?.awaitingRead == true ? nil : account.weekly, resets: resets)
        }
    }
}
