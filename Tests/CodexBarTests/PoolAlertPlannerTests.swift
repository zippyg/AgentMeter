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
            .init(id: "claude-switch-1796032800", kind: "claude-switch", provider: .claude, title: "Claude moved to Personal",
                  body: reasons[trigger]! + " Back on work at 13:30.", level: .active),
        ])
    }

    @Test
    func switchWithoutResetClockAndRecoverySwitch() {
        let overflow = self.evaluate(self.mode(self.switched(window: "sevenDay"), active: 1))
        #expect(overflow.posts.first?.body == "work-5 about to run out (weekly at 98%). Back on work time unknown.")
        let recovery = self.evaluate(self.mode(self.switched("recover-work", from: 1, to: 5)))
        #expect(recovery.posts == [
            .init(id: "claude-switch-1796032800", kind: "claude-switch", provider: .claude, title: "Claude moved to work-5",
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
            .init(id: "claude-switch-1796033400", kind: "claude-switch", provider: .claude, title: "Claude back on work-5",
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
        #expect(start.posts.first?.kind == "codex-all-used-up")
        #expect(Array(start.posts.dropFirst()) == [
            .init(id: id, kind: "codex-use-reset", provider: .codex, title: "Codex out: use a banked reset?",
                  body: "Pro and Plus used up until 13:30 (3h 30m). Plus has 2 resets saved.", level: .timeSensitive),
        ])
        let stored = try JSONDecoder().decode(Planner.Receipts.self, from: JSONEncoder().encode(start.receipts))
        var drifted = first
        let updatedEnd = self.hours(3.75)
        drifted.session = self.window(100, reset: updatedEnd)
        let repeatOutage = self.evaluate(codex: [drifted, second], first: true, receipts: stored)
        #expect(repeatOutage.posts.isEmpty)
        #expect(repeatOutage.removals.isEmpty)
        #expect(repeatOutage.receipts.outages["codex"]?.end == updatedEnd)
        let withinTwoHours = self.evaluate(codex: [first, second], now: self.hours(2), receipts: stored)
        #expect(withinTwoHours.posts.isEmpty)
        #expect(withinTwoHours.removals.isEmpty)
        second.weekly = self.window(17, reset: self.hours(29))
        second.session = nil
        let recovered = self.evaluate(codex: [first, second], receipts: stored)
        #expect(recovered.removals == ["codex-all-used-up-29934090", id])
        #expect(recovered.posts.isEmpty)
        #expect(recovered.receipts.outages.isEmpty)
        second.weekly = self.window(100, reset: self.hours(29))
        #expect(self.evaluate(codex: [drifted, second], receipts: recovered.receipts).posts.isEmpty)
        drifted.session = self.window(100, reset: self.hours(9))
        let next = self.evaluate(codex: [drifted, second], receipts: recovered.receipts)
        #expect(next.posts.map(\.kind) == ["codex-all-used-up", "pool-alerts-paused"])
        let missedRecovery = self.evaluate(codex: [drifted, second], now: self.hours(4), receipts: stored)
        #expect(missedRecovery.posts.map(\.kind) == ["codex-all-used-up", "codex-use-reset"])
        #expect(missedRecovery.removals == ["codex-all-used-up-29934090", id])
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
            .init(id: "claude-all-used-up-29934060", kind: "claude-all-used-up", provider: .claude, title: "Claude: all logins used up",
                  body: "Personal back 13:00. work-5 back 14:00. No banked resets.", level: .timeSensitive),
        ])
        let drifted = self.evaluate(
            self.mode(active: 1, reset: self.hours(3.25), state: "both_dry", resets: mode.resets),
            claude: [work, personal], receipts: start.receipts)
        #expect(drifted.posts.isEmpty)
        #expect(drifted.removals.isEmpty)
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
            .init(id: "claude-reset-expiry-weekly-29935260", kind: "claude-reset-expiry", provider: .claude, title: "Claude reset expires tomorrow",
                  body: "work-5: 1 of 2 saved resets expires Tue 09:00. Weekly is 20% used, so using it now gains you 20%.",
                  level: .active),
            .init(id: "codex-reset-expiry-credit-29934000", kind: "codex-reset-expiry", provider: .codex, title: "Codex reset expires today",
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
            .init(id: "claude-switch-failed-1796032800", kind: "claude-switch-failed", provider: .claude, title: "Claude switch failed",
                  body: "work-5 is out but the move to Personal failed (\(String(repeating: "x", count: 60))). Switch by hand.",
                  level: .timeSensitive),
            .init(id: "claude-sign-in-5-1796032800", kind: "claude-sign-in", provider: .claude, title: "Claude needs sign-in",
                  body: "work-5 is the active work login and needs /login.", level: .timeSensitive),
        ])
        #expect(self.evaluate(mode, claude: [work, self.personal], first: true, receipts: start.receipts).posts.isEmpty)
        #expect(self.evaluate(mode, first: true).posts.isEmpty)
        #expect(self.evaluate(mode, claude: [work, self.personal], first: true).posts.map(\.title) == ["Claude needs sign-in"])
        let signedIn = self.evaluate(mode, receipts: start.receipts)
        #expect(signedIn.removals == ["claude-sign-in-5-1796032800"])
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
    func advisoryCeilingResetsAtLondonMidnightAndCriticalAlertsBypassIt() {
        let codex = (1...41).map { index in
            Planner.Login(id: "codex:\(index)", name: "Pro", weekly: self.window(50),
                          resets: [.init(id: "credit-\(index)", expiresAt: self.hours(16))])
        }
        let eight = self.evaluate(codex: Array(codex.prefix(8)))
        #expect(eight.posts.count == 8)
        let switched = self.evaluate(self.mode(self.switched()), receipts: eight.receipts)
        #expect(switched.posts.map(\.pushKind) == ["claude-switch"])
        #expect(switched.receipts.dailyCount == 8)

        let forty = self.evaluate(codex: Array(codex.prefix(40)), receipts: switched.receipts)
        #expect(forty.receipts.dailyCount == 40)
        #expect(forty.posts.count == 32)
        let held = self.evaluate(codex: codex, receipts: forty.receipts)
        #expect(held.posts.map(\.kind) == ["pool-alerts-paused"])
        #expect(self.evaluate(codex: codex, receipts: held.receipts).posts.isEmpty)

        var work = self.work
        work.reading = .signInNeeded
        let event = self.switched("return-to-work", at: 100, from: 1, to: 5)
        let failure = Mode.Failure(at: event.at + 1, decision: "work-handoff", from: 5, to: 2, errors: [])
        let dry = Planner.Login(id: "codex:dry", name: "Pro", weekly: self.window(100, reset: self.hours(4)),
                                resets: [.init(id: "banked", expiresAt: nil)])
        let critical = self.evaluate(self.mode(event, failure: failure), claude: [work, self.personal], codex: [dry],
                                     now: self.now.addingTimeInterval(101), receipts: held.receipts)
        #expect(critical.posts.map(\.pushKind) == [
            "claude-switch", "claude-switch-failed", "claude-sign-in", "codex-all-used-up",
        ])
        #expect(critical.receipts.dailyCount == 40)

        let tomorrow = self.evaluate(codex: codex, now: self.hours(14), receipts: critical.receipts)
        #expect(tomorrow.posts.map(\.kind) == ["codex-reset-expiry"])
        #expect(tomorrow.receipts.dailyCount == 1)
    }

    @Test
    func repeatedAdvisoriesForOneLoginAreHeldForAnHour() {
        let codex = Planner.Login(
            id: "codex:one", name: "Pro", weekly: self.window(50),
            resets: (1...3).map { .init(id: "credit-\($0)", expiresAt: self.hours(4)) })
        let first = self.evaluate(codex: [codex])
        #expect(first.posts.map(\.kind) == ["codex-reset-expiry", "pool-alerts-paused"])
        let early = self.evaluate(codex: [codex], now: self.hours(0.9), receipts: first.receipts)
        #expect(early.posts.isEmpty)
        let later = self.evaluate(codex: [codex], now: self.hours(1), receipts: early.receipts)
        #expect(later.posts.map(\.kind) == ["codex-reset-expiry"])
    }

    @Test
    func switchFloodPostsOncePerTransitionPerHour() {
        let first = self.evaluate(self.mode(self.switched()))
        var receipts = first.receipts
        for offset in [10.0, 20, 30, 300, 900] {
            let repeatSwitch = self.evaluate(self.mode(self.switched(at: offset)),
                                             now: self.now.addingTimeInterval(offset), receipts: receipts)
            #expect(repeatSwitch.posts.isEmpty)
            receipts = repeatSwitch.receipts
        }
        let different = self.evaluate(
            self.mode(self.switched("work-handoff", at: 901, from: 2, to: 1)),
            now: self.now.addingTimeInterval(901), receipts: receipts)
        #expect(different.posts.map(\.kind) == ["claude-switch"])
        let later = self.evaluate(self.mode(self.switched(at: 3600)), now: self.hours(1), receipts: different.receipts)
        #expect(later.posts.map(\.kind) == ["claude-switch"])
        #expect(later.receipts.dailyCount == 0)
        #expect(later.receipts.recentPosts?.count == 2)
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

    private func twoSeatMode() throws -> Mode {
        let json = """
        {
          "schema": 2, "mode": "work", "active_account": 3, "work_account": 3,
          "updated_at": 1796032800, "next_seat": null,
          "work_seats": [
            {"account": 2, "role": "spent", "five_hour": 100, "weekly": 57,
             "resets": {"fiveHour": 1796049000, "sevenDay": 1796205600},
             "reading_age_seconds": 120, "back_at": 1796049000},
            {"account": 3, "role": "active", "five_hour": null, "weekly": 10,
             "resets": {"fiveHour": null, "sevenDay": 1796551200},
             "reading_age_seconds": 30, "back_at": null}
          ],
          "last_switch": {"at": 1796032800, "decision": "work-handoff", "from": 2, "to": 3,
                          "windows": ["fiveHour"], "trigger": "limit"},
          "notices": [{"kind": "weekly-spent", "account": 2, "suggested_account": 4}]
        }
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Mode.self, from: Data(json.utf8))
    }

    private var seatLogins: [Planner.Login] {
        [self.personal, .init(id: "claude:cswap:2", name: "work-1"),
         .init(id: "claude:cswap:3", name: "work-2"), .init(id: "claude:cswap:4", name: "work-3")]
    }

    @Test func decodesTwoSeatModeAndPassiveHandoff() throws {
        var mode = try self.twoSeatMode()
        #expect(mode.schema == 2)
        #expect(mode.workAccount == 3)
        #expect(mode.nextSeat == nil)
        #expect(mode.workSeats?.map(\.role) == [.spent, .active])
        #expect(mode.workSeats?.first?.fiveHour == 100)
        #expect(mode.workSeats?.first?.weekly == 57)
        #expect(mode.workSeats?.first?.resets?.fiveHour == 1_796_049_000)
        #expect(mode.workSeats?.first?.resets?.sevenDay == 1_796_205_600)
        #expect(mode.workSeats?.first?.readingAgeSeconds == 120)
        #expect(mode.workSeats?.first?.backAt == 1_796_049_000)
        #expect(mode.workSeats?.last?.resets?.fiveHour == nil)
        #expect(mode.workSeats?.last?.backAt == nil)
        #expect(mode.notices?.first?.suggestedAccount == 4)
        mode.notices = nil
        let plan = self.evaluate(mode, claude: self.seatLogins)
        #expect(plan.posts == [
            .init(id: "claude-switch-1796032800", kind: "claude-switch", provider: .claude, title: "Claude on work-2",
                  body: "work-1 used its 5 hours. Back at 14:30.", level: .passive),
        ])
        #expect(self.evaluate(mode, claude: self.seatLogins, receipts: plan.receipts).posts.isEmpty)
    }

    @Test func bothSpentOverflowAndReturnUseExistingReceipts() throws {
        let first = try self.twoSeatMode()
        let seat = try #require(first.workSeats?.first)
        let reset = self.hours(4.5).timeIntervalSince1970
        var away = Mode(mode: "overflow", activeAccount: 1, workAccount: 2, nextResetAt: reset,
                        updatedAt: self.now.timeIntervalSince1970,
                        lastSwitch: self.switched(from: 3, to: 1))
        away.workSeats = [seat, .init(account: 3, role: .spent, fiveHour: 100, weekly: 10,
                                     resets: nil, readingAgeSeconds: 60, backAt: reset + 1800)]
        let overflow = self.evaluate(away, claude: self.seatLogins)
        #expect(overflow.posts == [
            .init(id: "claude-switch-1796032800", kind: "claude-switch", provider: .claude, title: "Claude moved to Personal",
                  body: "Both work seats used their 5 hours. Back on work at 14:30.", level: .active),
        ])
        #expect(self.evaluate(away, claude: self.seatLogins, receipts: overflow.receipts).posts.isEmpty)
        let back = self.mode(self.switched("return-to-work", at: 300, from: 1, to: 2), active: 2)
        let returned = self.evaluate(back, claude: self.seatLogins, now: self.now.addingTimeInterval(300),
                                     receipts: overflow.receipts)
        #expect(returned.removals == overflow.posts.map(\.id))
        #expect(returned.posts == [
            .init(id: "claude-switch-1796033100", kind: "claude-switch", provider: .claude, title: "Claude back on work-1",
                  body: "5h window reset. Personal used 14% while covering.", level: .passive),
        ])
        #expect(self.evaluate(back, claude: self.seatLogins, receipts: returned.receipts).posts.isEmpty)
    }

    @Test func weeklySpentIsOncePerSeatAndWeeklyWindowAndRespectsDailyCap() throws {
        var mode = try self.twoSeatMode()
        mode.lastSwitch = nil
        let notice = try #require(mode.notices?.first)
        mode.notices = [notice, notice]
        let first = self.evaluate(mode, claude: self.seatLogins, first: true)
        #expect(first.posts == [
            .init(id: "claude-weekly-spent-2-1796205600", kind: "claude-weekly-spent", provider: .claude, title: "Move a work seat",
                  body: "work-1 used its weekly allowance. Move its seat to work-3 (fresh).", level: .active),
        ])
        let restored = try JSONDecoder().decode(Planner.Receipts.self, from: JSONEncoder().encode(first.receipts))
        mode.notices = [.init(kind: "weekly-spent", account: 2, suggestedAccount: 3)]
        #expect(self.evaluate(mode, claude: self.seatLogins, receipts: restored).posts.isEmpty)
        mode.notices?.append(.init(kind: "weekly-spent", account: 3, suggestedAccount: 4))
        let other = self.evaluate(mode, claude: self.seatLogins, receipts: restored)
        #expect(other.posts.map(\.id) == ["claude-weekly-spent-3-1796551200"])

        var capped = restored
        capped.dailyCount = 40
        #expect(self.evaluate(mode, claude: self.seatLogins, receipts: capped).posts.map(\.kind) == ["pool-alerts-paused"])
        #expect(self.evaluate(mode, claude: self.seatLogins, enabled: false).posts.isEmpty)

        let next = self.hours(9 * 24).timeIntervalSince1970
        mode.workSeats = [.init(account: 2, role: .spent, fiveHour: nil, weekly: 100,
                                resets: .init(fiveHour: nil, sevenDay: next), readingAgeSeconds: 30, backAt: next)]
        #expect(self.evaluate(mode, claude: self.seatLogins, now: self.hours(7 * 24),
                              receipts: other.receipts).posts.map(\.title) == ["Move a work seat"])
    }

    @Test func weeklySpentSurvivesResetSourceDriftAcrossMidnightAndStopsAfterSeatMove() throws {
        var mode = try self.twoSeatMode()
        mode.lastSwitch = nil
        let midnight = self.hours(38).timeIntervalSince1970
        let initialReset = midnight - 5 * 60
        mode.workSeats = [.init(account: 2, role: .spent, fiveHour: nil, weekly: 100,
                                resets: .init(fiveHour: nil, sevenDay: initialReset),
                                readingAgeSeconds: 30, backAt: initialReset)]
        let start = self.evaluate(mode, claude: self.seatLogins)
        #expect(start.posts.map(\.kind) == ["claude-weekly-spent"])

        var logins = self.seatLogins
        let index = try #require(logins.firstIndex { $0.id == "claude:cswap:2" })
        let driftedReset = Date(timeIntervalSince1970: initialReset + 15 * 60)
        logins[index].weekly = self.window(100, reset: driftedReset)
        mode.workSeats = [.init(account: 2, role: .spent, fiveHour: nil, weekly: 100,
                                resets: nil, readingAgeSeconds: 30, backAt: nil)]
        let repeatPoll = self.evaluate(mode, claude: logins, now: self.now.addingTimeInterval(300),
                                       receipts: start.receipts)
        #expect(repeatPoll.posts.isEmpty)
        #expect(repeatPoll.receipts.dailyCount == 1)

        logins[index].reading = .noSeat
        #expect(self.evaluate(mode, claude: logins).posts.isEmpty)
        logins[index].reading = .live
        mode.workSeats = [.init(account: 4, role: .next, fiveHour: 0, weekly: 0,
                                resets: nil, readingAgeSeconds: 30, backAt: nil)]
        let moved = self.evaluate(mode, claude: logins)
        #expect(moved.posts.isEmpty)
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
        #expect(mode.schema == nil)
        #expect(mode.workSeats == nil)
        #expect(mode.nextSeat == nil)
        #expect(mode.notices == nil)
        #expect(mode.decision == "stay")
        #expect(mode.lastFailure == nil)
        #expect(mode.lastSwitch?.personalWeekly == 20)
        #expect(self.evaluate(mode).posts.first?.body == "work-5 about to run out (5h at 98%). Back on work at 13:30.")
    }

    @Test
    func modeDecodingSurvivesNullSuggestionAndUnknownSeatValues() throws {
        let json = """
        {
          "mode": "work", "active_account": 3, "work_account": 3,
          "next_reset_at": null, "updated_at": 1796032800, "decision": "stay",
          "last_switch": null, "last_failure": null, "resets": null, "schema": 2,
          "work_seats": [
            {"account": 3, "label": "work-2", "role": "active", "five_hour": 2, "weekly": 0,
             "resets": {"fiveHour": 1796050000, "sevenDay": 1796600000}, "reading_age_seconds": 30, "back_at": null},
            {"account": 2, "label": "work-1", "role": "standby", "five_hour": 98, "weekly": 64,
             "resets": null, "reading_age_seconds": 30, "back_at": null}
          ],
          "next_seat": null,
          "notices": [
            {"kind": "weekly-spent", "account": 2, "suggested_account": null},
            {"kind": "something-new", "detail": "x"}
          ]
        }
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let mode = try decoder.decode(Mode.self, from: Data(json.utf8))
        #expect(mode.activeAccount == 3)
        #expect(mode.workSeats?.map(\.account) == [3])
        #expect(mode.notices?.count == 1)
        #expect(mode.notices?.first?.suggestedAccount == nil)
    }
}
