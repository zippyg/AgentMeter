import CodexBarCore
import Foundation
import UserNotifications

@MainActor
final class PoolAlertNotifier {
    static let receiptsKey = "poolAlertReceipts"
    private let defaults: UserDefaults
    private var receipts: PoolAlertPlanner.Receipts
    private var hasEvaluatedMode = false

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
        let mode = presentation.claudeMode()
        let logins = Dictionary(uniqueKeysWithValues: providers.map {
            ($0, presentation.alertLogins(for: $0, codexReadFailed: codexReadFailed))
        })
        let planner = PoolAlertPlanner(
            now: presentation.model.now, enabled: enabled, logins: logins,
            mode: mode, firstModeEvaluation: !self.hasEvaluatedMode)
        if mode != nil { self.hasEvaluatedMode = true }
        let plan = planner.evaluate(receipts: self.receipts)
        if self.receipts != plan.receipts {
            self.receipts = plan.receipts
            self.defaults.set(try? JSONEncoder().encode(self.receipts), forKey: Self.receiptsKey)
        }

        AppNotifications.shared.removeDelivered(identifiers: plan.removals)
        for post in plan.posts {
            let tracked = self.tracks(post.id)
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
                isCurrent: { [weak self] in
                    isCurrent(post.provider) && (!tracked || self?.tracks(post.id) == true)
                })
        }
    }

    private func tracks(_ id: String) -> Bool {
        self.receipts.overflow?.id == id || self.receipts.failureID == id || self.receipts.signInID == id
            || self.receipts.outages.values.contains { $0.id == id }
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
