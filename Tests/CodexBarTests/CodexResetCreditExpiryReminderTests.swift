@testable import AgentMeter
@testable import CodexBarCore
import Foundation
import Testing

@MainActor
struct CodexResetCreditExpiryReminderTests {
    @Test(arguments: [86400.0, 3600.0])
    func inheritedCreditCountdownIsSilentEvenWithTheOldSettingEnabled(leadTime: TimeInterval) throws {
        let now = CodexQuotaReminderTests.now
        let expiry = now.addingTimeInterval(leadTime)
        let data = Data("""
        {"credits": [{"status": "available", "id": "invented-reset", "expires_at": \(expiry.timeIntervalSince1970)}]}
        """.utf8)
        let snapshot = UsageSnapshot(
            primary: nil, secondary: nil,
            codexResetCredits: try JSONDecoder().decode(CodexResetCredits.self, from: data), updatedAt: now)
        let defaults = CodexQuotaReminderTests().defaults()
        defaults.set(true, forKey: "codexResetCreditExpiryCountdownEnabled")
        let notifier = CodexQuotaReminderNotifier(userDefaults: defaults)
        #expect(notifier.reminders(snapshot: snapshot, owner: "invented-owner", weeklyEnabled: true, now: now).isEmpty)
        #expect(notifier.reminders(snapshot: snapshot, owner: "invented-owner", weeklyEnabled: false, now: now).isEmpty)
        #expect(defaults.stringArray(forKey: CodexQuotaReminderNotifier.receiptsKey)?.isEmpty == true)
    }
}
