@testable import AgentMeter
import CodexBarCore
import Foundation
import Testing

struct PoolAlertPlannerTests {
    private typealias Planner = PoolAlertPlanner
    private typealias Mode = UsagePoolPresentation.ClaudeMode

    private let now = Date(timeIntervalSince1970: 1_796_032_800) // Monday 30 November 2026, 10:00 UTC
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func hours(_ hours: Double) -> Date {
        self.now.addingTimeInterval(hours * 3600)
    }

    private func window(_ percent: Double, reset: Date? = nil) -> RateWindow {
        RateWindow(usedPercent: percent, windowMinutes: 10080, resetsAt: reset, resetDescription: nil)
    }

    private var work: Planner.Login { .init(id: "claude:cswap:5", name: "work-5") }
    private var personal: Planner.Login {
        .init(id: "claude:cswap:1", name: "Personal", isPersonal: true, weekly: self.window(43.6))
    }

    private func mode(
        _ event: Mode.Switch? = nil, failure: Mode.Failure? = nil, active: Int = 5,
        reset: Date? = nil, state: String = "work",
        resets: [String: [String: TimeInterval?]?]? = nil) -> Mode
    {
        .init(mode: state, activeAccount: active, workAccount: 5, nextResetAt: reset?.timeIntervalSince1970,
              updatedAt: self.now.timeIntervalSince1970, lastSwitch: event, lastFailure: failure, resets: resets)
    }

    private func switched(
        _ decision: String = "overflow-to-personal", at offset: TimeInterval = 0,
        from: Int = 5, to: Int = 1, window: String = "fiveHour",
        trigger: String = "limit", personalWeekly: Double? = 30.1) -> Mode.Switch
    {
        .init(at: self.now.timeIntervalSince1970 + offset, decision: decision, from: from, to: to,
              windows: [window, "sevenDay"], trigger: trigger, workPct: [window: 97.9],
              personalWeekly: personalWeekly)
    }

    private func evaluate(
        _ mode: Mode? = nil, claude: [Planner.Login]? = nil, codex: [Planner.Login]? = nil,
        enabled: Bool = true, first: Bool = false, now: Date? = nil,
        receipts: Planner.Receipts = .init()) -> Planner.Plan
    {
        var logins: [UsageProvider: [Planner.Login]] = [:]
        logins[.claude] = claude ?? (mode == nil ? nil : [self.work, self.personal])
        logins[.codex] = codex
        return Planner(now: now ?? self.now, calendar: self.calendar, enabled: enabled, logins: logins,
                       mode: mode, firstModeEvaluation: first).evaluate(receipts: receipts)
    }

    @Test(arguments: [
        "limit", "stuck", "pace",
    ])
    func switchCopyUsesFirstWindowAndTrigger(trigger: String) {
        let reasons = [
            "limit": "work-5 about to run out (5h at 98%).",
            "stuck": "work-5 stopped updating at 98% (5h), so it is treated as full.",
            "pace": "work-5 on pace to run out within minutes (5h at 98%).",
        ]
        let event = self.switched(trigger: trigger)
        let plan = self.evaluate(self.mode(event, active: 1, reset: self.hours(3.5)))
        #expect(plan.posts == [
            .init(id: "claude-switch-1796032800", provider: .claude, title: "Claude moved to Personal",
                  body: reasons[trigger]! + " Back on work at 13:30.", level: .active),
        ])
    }

    @Test
    func switchWithoutResetClockAndRecoverySwitch() {
        let overflow = self.evaluate(self.mode(self.switched(window: "sevenDay"), active: 1))
        #expect(overflow.posts.first?.body == "work-5 about to run out (weekly at 98%). Back on work time unknown.")
        let recovery = self.evaluate(self.mode(self.switched("recover-work", from: 1, to: 5)))
        #expect(recovery.posts == [
            .init(id: "claude-switch-1796032800", provider: .claude, title: "Claude moved to work-5",
                  body: "Personal lost its seat or needs sign-in.", level: .active),
        ])
    }

    @Test
    func oldSwitchIsSilentAndReceiptSurvivesRestart() throws {
        let mode = self.mode(self.switched(at: -600))
        let first = self.evaluate(mode, first: true)
        #expect(first.posts.isEmpty)
        #expect(first.receipts.lastSwitch == self.now.timeIntervalSince1970 - 600)
        #expect(self.evaluate(mode, receipts: first.receipts).posts.isEmpty)

        let live = self.evaluate(self.mode(self.switched()))
        let restored = try JSONDecoder().decode(Planner.Receipts.self, from: JSONEncoder().encode(live.receipts))
        #expect(self.evaluate(self.mode(self.switched()), first: true, receipts: restored).posts.isEmpty)
        #expect(self.evaluate(self.mode(self.switched()), receipts: restored).posts.isEmpty)
    }

    @Test
    func switchJustBeforeRelaunchStillPostsButOldOneDoesNot() {
        var receipts = Planner.Receipts()
        receipts.lastSwitch = self.now.timeIntervalSince1970 - 7200
        let recent = self.evaluate(self.mode(self.switched(at: -120), active: 1), receipts: receipts)
        #expect(recent.posts.map(\.title) == ["Claude moved to Personal"])

        let old = self.evaluate(self.mode(self.switched(at: -2400), active: 1), receipts: receipts)
        #expect(old.posts.isEmpty)
        #expect(old.receipts.lastSwitch == self.now.timeIntervalSince1970 - 2400)
    }

    @Test
    func returnRemovesOverflowAndUsesPersonalWeeklyDelta() {
        let away = self.evaluate(self.mode(self.switched(window: "sevenDay"), active: 1))
        let event = self.switched("return-to-work", at: 600, from: 1, to: 5)
        let back = self.evaluate(self.mode(event), now: self.now.addingTimeInterval(600), receipts: away.receipts)
        #expect(back.removals == away.posts.map(\.id))
        #expect(back.posts == [
            .init(id: "claude-switch-1796033400", provider: .claude, title: "Claude back on work-5",
                  body: "Weekly window reset. Personal used 14% while covering.", level: .passive),
        ])
        #expect(self.evaluate(self.mode(event)).posts.first?.body == "Work window reset.")
        var resetPersonal = self.personal
        resetPersonal.weekly = self.window(1)
        let reset = self.evaluate(self.mode(event), claude: [self.work, resetPersonal], receipts: away.receipts)
        #expect(reset.posts.first?.body == "Weekly window reset.")
    }

    @Test
    func outageWithResetsUsesSoonestReturnAndMostResets() throws {
        let first = Planner.Login(id: "codex:one", name: "Pro", session: self.window(100, reset: self.hours(3.5)),
                                  resets: [.init(id: "one", expiresAt: nil)])
        var second = Planner.Login(id: "codex:two", name: "Plus", session: self.window(100, reset: self.hours(3)),
                                   weekly: self.window(100, reset: self.hours(29)),
                                   resets: [.init(id: "two", expiresAt: nil), .init(id: "three", expiresAt: nil)])
        let unseated = Planner.Login(id: "codex:three", name: "Other", reading: .noSeat, weekly: self.window(15))
        let start = self.evaluate(codex: [first, second, unseated], first: true)
        let id = "codex-use-reset-29934090"
        #expect(start.posts == [
            .init(id: id, provider: .codex, title: "Codex out: use a banked reset?",
                  body: "Pro and Plus used up until 13:30 (3h 30m). Plus has 2 resets saved.", level: .timeSensitive),
        ])
        let stored = try JSONDecoder().decode(Planner.Receipts.self, from: JSONEncoder().encode(start.receipts))
        var sameMinute = first
        sameMinute.session = self.window(100, reset: self.hours(3.5).addingTimeInterval(15))
        let repeatOutage = self.evaluate(codex: [sameMinute, second], first: true, receipts: stored)
        #expect(repeatOutage.posts.isEmpty)
        #expect(repeatOutage.removals.isEmpty)
        let withinTwoHours = self.evaluate(codex: [first, second], now: self.hours(2), receipts: stored)
        #expect(withinTwoHours.posts.isEmpty)
        #expect(withinTwoHours.removals.isEmpty)
        second.weekly = self.window(17, reset: self.hours(29))
        second.session = nil
        let recovered = self.evaluate(codex: [first, second], receipts: stored)
        #expect(recovered.removals == [id])
        #expect(recovered.posts.isEmpty)
        #expect(recovered.receipts.outages.isEmpty)
    }

    @Test
    func outageWithoutResetsUsesPublishedBothDryAndSortedReturns() {
        var work = self.work
        work.session = self.window(98, reset: self.hours(4))
        work.resets = [.init(id: "later", expiresAt: nil, usableNow: false)]
        var personal = self.personal
        personal.weekly = self.window(98, reset: self.hours(3))
        let mode = self.mode(active: 1, reset: self.hours(3), state: "both_dry", resets: [
            "work": ["fiveHour": self.hours(4).timeIntervalSince1970],
            "personal": ["sevenDay": self.hours(3).timeIntervalSince1970],
        ])
        let start = self.evaluate(mode, claude: [work, personal], first: true)
        #expect(start.posts == [
            .init(id: "claude-all-used-up-29934060", provider: .claude, title: "Claude: all logins used up",
                  body: "Personal back 13:00. work-5 back 14:00. No banked resets.", level: .timeSensitive),
        ])
        let recovery = self.evaluate(self.mode(), claude: [work, personal], receipts: start.receipts)
        #expect(recovery.removals == start.posts.map(\.id))
    }

    @Test
    func onlyConfirmedOutagesOverTwoHoursQualify() {
        let rateLimited = Planner.Login(id: "codex:one", name: "Pro", reading: .rateLimited,
                                        weekly: self.window(100, reset: self.hours(10)))
        var second = Planner.Login(id: "codex:two", name: "Plus", weekly: self.window(100, reset: self.hours(2)))
        #expect(self.evaluate(codex: [rateLimited, second]).posts.isEmpty)
        second.weekly = self.window(100)
        #expect(self.evaluate(codex: [rateLimited, second]).posts.isEmpty)
        #expect(self.evaluate(codex: [rateLimited]).posts.isEmpty)
    }

    @Test
    func expiriesUseWeeklyThresholdAndOneReceiptPerCreditOrGrant() {
        let codex = Planner.Login(id: "codex:one", name: "Pro", weekly: self.window(37.8),
                                  resets: [.init(id: "credit", expiresAt: self.hours(2))])
        var work = self.work
        work.weekly = self.window(20)
        work.resets = [.init(id: "weekly", expiresAt: self.hours(23), count: 2)]
        let plan = self.evaluate(claude: [work], codex: [codex])
        #expect(plan.posts == [
            .init(id: "claude-reset-expiry-weekly-29935260", provider: .claude, title: "Claude reset expires tomorrow",
                  body: "work-5: 1 of 2 saved resets expires Tue 09:00. Weekly is 20% used, so using it now gains you 20%.",
                  level: .active),
            .init(id: "codex-reset-expiry-credit-29934000", provider: .codex, title: "Codex reset expires today",
                  body: "Pro: 1 of 1 saved reset expires 12:00. Weekly is 38% used, so using it now gains you 38%.",
                  level: .active),
        ])
        #expect(self.evaluate(claude: [work], codex: [codex], receipts: plan.receipts).posts.isEmpty)
        var below = codex
        below.weekly = self.window(19.9)
        #expect(self.evaluate(codex: [below]).posts.isEmpty)
    }

    @Test
    func failureAndSignInPostOnceAndClearIndependently() {
        var work = self.work
        work.reading = .signInNeeded
        let failure = Mode.Failure(at: self.now.timeIntervalSince1970, decision: "overflow-to-personal",
                                   from: 5, to: 1, errors: ["previous", String(repeating: "x", count: 65)])
        let mode = self.mode(failure: failure)
        let start = self.evaluate(mode, claude: [work, self.personal])
        #expect(start.posts == [
            .init(id: "claude-switch-failed-1796032800", provider: .claude, title: "Claude switch failed",
                  body: "work-5 is out but the move to Personal failed (\(String(repeating: "x", count: 60))). Switch by hand.",
                  level: .timeSensitive),
            .init(id: "claude-sign-in-5", provider: .claude, title: "Claude needs sign-in",
                  body: "work-5 is the active work login and needs /login.", level: .timeSensitive),
        ])
        #expect(self.evaluate(mode, claude: [work, self.personal], first: true, receipts: start.receipts).posts.isEmpty)
        #expect(self.evaluate(mode, first: true).posts.isEmpty)
        #expect(self.evaluate(mode, claude: [work, self.personal], first: true).posts.map(\.title) == ["Claude needs sign-in"])
        let signedIn = self.evaluate(mode, receipts: start.receipts)
        #expect(signedIn.removals == ["claude-sign-in-5"])
        let switched = self.evaluate(
            self.mode(self.switched(at: 60), failure: failure, active: 1),
            now: self.now.addingTimeInterval(60), receipts: signedIn.receipts)
        #expect(switched.removals == ["claude-switch-failed-1796032800"])
        let nextEpisode = self.evaluate(
            mode, claude: [work, self.personal], receipts: signedIn.receipts)
        #expect(nextEpisode.posts.map(\.title) == ["Claude needs sign-in"])
    }

    @Test
    func failedSwitchWithoutErrorsAndInactiveSignIn() {
        var personal = self.personal
        personal.reading = .signInNeeded
        let failure = Mode.Failure(at: self.now.timeIntervalSince1970, decision: "overflow-to-personal",
                                   from: 5, to: 1, errors: [])
        let plan = self.evaluate(self.mode(failure: failure), claude: [self.work, personal])
        #expect(plan.posts.map(\.body) == ["work-5 is out but the move to Personal failed. Switch by hand."])
    }

    @Test
    func capIsSharedAcrossProvidersAndResetsAtLocalMidnight() {
        let codex = Planner.Login(
            id: "codex:one", name: "Pro", weekly: self.window(50),
            resets: (1...10).map { .init(id: "credit-\($0)", expiresAt: self.hours(20)) })
        let mode = self.mode(self.switched())
        let start = self.evaluate(mode, codex: [codex])
        #expect(start.posts.count == 9)
        #expect(start.receipts.dailyCount == 8)
        #expect(start.posts.last?.title == "AgentMeter paused alerts for today")
        #expect(start.posts.last?.body == "Too many changes today. Open AgentMeter to see the latest.")
        #expect(start.posts.last?.level == .passive)
        #expect(self.evaluate(mode, codex: [codex], now: self.hours(1), receipts: start.receipts).posts.isEmpty)
        let tomorrow = self.evaluate(codex: [codex], now: self.hours(15), receipts: start.receipts)
        #expect(tomorrow.posts.count == 3)
        #expect(tomorrow.receipts.dailyCount == 3)
    }

    @Test
    func thirdSwitchWarnsOnceAndFurtherSwitchesAreSuppressed() {
        let first = self.evaluate(self.mode(self.switched()))
        let second = self.evaluate(
            self.mode(self.switched("return-to-work", at: 300, from: 1, to: 5)),
            now: self.now.addingTimeInterval(300), receipts: first.receipts)
        let third = self.evaluate(self.mode(self.switched(at: 600)), now: self.now.addingTimeInterval(600),
                                  receipts: second.receipts)
        #expect(third.posts == [
            .init(id: "claude-flapping-1796033400", provider: .claude, title: "Claude switcher is flapping",
                  body: "3 switches in 30 minutes. Check the Claude tab.", level: .passive),
        ])
        let fourth = self.evaluate(
            self.mode(self.switched("return-to-work", at: 900, from: 1, to: 5)),
            now: self.now.addingTimeInterval(900), receipts: third.receipts)
        #expect(fourth.posts.isEmpty)
        let later = self.evaluate(self.mode(self.switched(at: 2500)), now: self.now.addingTimeInterval(2500),
                                  receipts: fourth.receipts)
        #expect(later.posts.first?.title == "Claude moved to Personal")
    }

    @Test
    func disabledAlertsAndProviderStaySilent() {
        let login = Planner.Login(id: "codex:one", name: "Plus", weekly: self.window(100, reset: self.hours(4)),
                                  resets: [.init(id: "credit", expiresAt: self.hours(3))])
        let mode = self.mode(self.switched())
        let disabled = self.evaluate(mode, codex: [login], enabled: false)
        #expect(disabled.posts.isEmpty)
        #expect(disabled.receipts.dailyCount == 0)
        let withNoProviders = Planner(now: self.now, enabled: true, logins: [:], mode: mode)
            .evaluate(receipts: .init())
        #expect(withNoProviders.posts.isEmpty)
    }

    @Test @MainActor
    func settingDefaultsOnAndPersists() {
        let suite = "PoolAlertSettings-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        func settings() -> SettingsStore {
            SettingsStore(userDefaults: defaults, configStore: testConfigStore(suiteName: suite),
                          zaiTokenStore: NoopZaiTokenStore(), syntheticTokenStore: NoopSyntheticTokenStore())
        }
        let original = settings()
        #expect(original.poolAlertsEnabled)
        #expect(!original.quotaWarningNotificationsEnabled)
        original.poolAlertsEnabled = false
        #expect(!settings().poolAlertsEnabled)
    }

    @Test
    func receiptHistoryIsBounded() {
        let receipts = Planner.Receipts(seen: (0...300).map(String.init))
        let plan = self.evaluate(receipts: receipts)
        #expect(plan.receipts.seen.count == 256)
        #expect(plan.receipts.seen.last == "300")
    }

    @Test
    func modeDecodingPreservesSnakeCaseNullsAndWindowKeys() throws {
        let json = """
        {
          "mode": "overflow", "active_account": 1, "work_account": 5,
          "next_reset_at": 1796045400, "updated_at": 1796032800, "decision": "stay",
          "last_switch": {
            "at": 1796032800, "decision": "overflow-to-personal", "from": 5, "to": 1,
            "windows": ["fiveHour"], "trigger": "limit",
            "work_pct": {"fiveHour": 98, "sevenDay": null}, "personal_weekly": 20
          },
          "last_failure": null, "resets": {"work": {"fiveHour": 1796045400, "sevenDay": null}, "personal": null}
        }
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let mode = try decoder.decode(Mode.self, from: Data(json.utf8))
        #expect(mode.decision == "stay")
        #expect(mode.lastFailure == nil)
        #expect(mode.lastSwitch?.personalWeekly == 20)
        #expect(self.evaluate(mode).posts.first?.body == "work-5 about to run out (5h at 98%). Back on work at 13:30.")
    }
}
