import Foundation
import Testing
@testable import CodexBarCore

struct UsagePoolClaudeCacheTests {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    private func account(
        error: String? = nil, added: String = "first", history: [String: Date] = [:], age: TimeInterval = 600,
        readStatus: (String) -> Data? = { _ in nil }) throws -> UsagePoolForecast.Account
    {
        let reset = ISO8601DateFormatter().string(from: self.now.addingTimeInterval(-60))
        let nextReset = ISO8601DateFormatter().string(from: self.now.addingTimeInterval(3600))
        let measured = self.now.timeIntervalSince1970 - age
        let attempt = error == nil ? measured : self.now.timeIntervalSince1970 - 30
        let failure = error.map { #""\#($0)""# } ?? "null"
        let cache = try UsagePoolClaudeCache.accounts(
            usage: Data("""
            {"schemaVersion":2,"accounts":{"1":{"email":"fixture@example.invalid",
             "fetchedAt":\(measured),"lastAttemptAt":\(attempt),"lastError":\(failure),
             "lastGood":{"five_hour":{"pct":100,"resets_at":"\(reset)"},
             "seven_day":{"pct":100,"resets_at":"\(nextReset)"},
             "scoped":[{"name":"Fable","pct":92,"resets_at":"\(nextReset)"}]}}}}
            """.utf8),
            sequence: Data("""
            {"activeAccountNumber":1,"accounts":{"1":{"email":"fixture@example.invalid","added":"\(added)"}}}
            """.utf8),
            umbrella: Data("{}".utf8), now: self.now)
        return try #require(UsagePoolClaudeCache.merging(
            feed: nil, cache: cache, now: self.now, noSeatHistory: history, statusLineUsage: readStatus).first)
    }

    @Test(arguments: ["http-403", "Organization has disabled Claude subscription access"])
    func lastNonRateLimitedFailureSurvives429UntilSuccessOrSignInChange(error: String) throws {
        let seatless = try self.account(error: error)
        let key = try #require(seatless.claudeSignInKey)
        let observed = try #require(seatless.claudeNoSeatObservedAt)
        let history = [key: observed]
        let throttled = try self.account(error: "http-429", history: history)
        #expect(seatless.claudeReadFailure == .noSeat)
        #expect(throttled.claudeReadFailure == .noSeat)
        #expect(throttled.claudeLastAttempt?.outcome == .rateLimited)
        #expect(throttled.claudeNoSeatObservedAt == observed)

        let recovered = try self.account(history: history, age: 10)
        #expect(recovered.claudeReadFailure == nil)
        #expect(recovered.claudeNoSeatObservedAt == nil)
        let signedIn = try self.account(error: "http-429", added: "second", history: history)
        #expect(signedIn.claudeReadFailure == .rateLimited)
        #expect(signedIn.claudeNoSeatObservedAt == nil)
    }

    @Test func statusLinePreservesFableAndItsReadTime() throws {
        let measured = self.now.timeIntervalSince1970 - 120
        let reset = self.now.timeIntervalSince1970 + 3600
        let account = try self.account(error: "http-429") { key in
            Data("""
            {"account_key":"\(key)","measured_at":\(measured),"rate_limits":{
             "five_hour":{"used_percentage":5,"resets_at":\(reset)},
             "seven_day":{"used_percentage":12,"resets_at":\(reset)}}}
            """.utf8)
        }
        #expect(account.measuredAt == self.now.addingTimeInterval(-120))
        #expect(account.session?.usedPercent == 5)
        #expect(account.weekly?.usedPercent == 12)
        #expect(account.scoped.first?.title == "Fable")
        #expect(account.scoped.first?.window.usedPercent == 92)
        #expect(account.claudeScopedMeasuredAt == self.now.addingTimeInterval(-600))
        #expect(account.claudeLastAttempt?.outcome == .rateLimited)
        #expect(!account.claudeSessionResetSinceReading)
    }

    @Test func lastGoodAndResetStateAreIndependentOfLatestAttempt() throws {
        let account = try self.account(error: "http-429")
        #expect(account.session?.usedPercent == 100)
        #expect(account.weekly?.usedPercent == 100)
        #expect(account.measuredAt == self.now.addingTimeInterval(-600))
        #expect(account.claudeLastAttempt?.at == self.now.addingTimeInterval(-30))
        #expect(account.claudeLastAttempt?.outcome == .rateLimited)
        #expect(account.claudeSessionResetSinceReading)
        #expect(!account.claudeWeeklyResetSinceReading)
        #expect(account.weekly?.resetsAt == self.now.addingTimeInterval(3600))
    }
}
